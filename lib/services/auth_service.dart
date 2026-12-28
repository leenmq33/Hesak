import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

import '../core/data/hesak_mode_store.dart';
import '../core/theme/hesak_palette.dart';
import 'ai/hesak_tts_service.dart';

// =====================================================================
//  AUTH SERVICE — the ONLY place that talks to the account system.
//
//  Connected to Firebase:
//    - Firebase Authentication: the account (email, password, verification).
//    - Cloud Firestore users/{uid}: the profile (name, voice, call name,
//      appearance...).
//
//  Used by: the sign in / sign up screens (lib/screens/auth), the splash
//  screen (restoreSession), الرئيسية (the name in the greeting) and
//  الإعدادات (every account setting + حذف الحساب).
//  Screens rebuild on changes with ListenableBuilder(listenable: AuthService.instance).
//
//  Sections below: sign up / log in · email verification · password reset ·
//  call name · account settings · helpers.
// =====================================================================

/// The voice the app uses to read texts out loud.
enum HesakVoice { male, female }

/// What happened with the last email-verification link that opened the app.
///   idle      = nothing to show
///   verifying = the link is being checked with Firebase
///   verified  = the email is verified now
///   failed    = the link expired or was already used
enum EmailLinkStatus { idle, verifying, verified, failed }

/// Result of an account action: success, or a message to show the user.
class AuthResult {
  final bool isSuccess;
  final String? errorMessage; // Arabic message shown under the button

  /// true = right email + password, but the email isn't verified yet
  /// (the login form then moves to the "تأكيد البريد" step).
  final bool needsEmailVerification;

  const AuthResult.success()
      : isSuccess = true,
        errorMessage = null,
        needsEmailVerification = false;

  const AuthResult.failure(this.errorMessage)
      : isSuccess = false,
        needsEmailVerification = false;

  const AuthResult.emailNotVerified()
      : isSuccess = false,
        errorMessage = 'لم يتم تأكيد بريدك الإلكتروني بعد',
        needsEmailVerification = true;
}

/// Sign up, log in, reset password, the "call name", and the account
/// settings (الإعدادات). Use it everywhere through `AuthService.instance`.
///
/// It's a ChangeNotifier: widgets that show the user's info (e.g. the home
/// greeting) rebuild when it changes, using ListenableBuilder.
class AuthService extends ChangeNotifier {
  AuthService._(); // Only one AuthService in the whole app
  static final AuthService instance = AuthService._();

  final FirebaseAuth _auth = FirebaseAuth.instance;
  final FirebaseFirestore _db = FirebaseFirestore.instance;

  /// The user's profile document: users/{uid}
  DocumentReference<Map<String, dynamic>> _userDoc(String uid) =>
      _db.collection('users').doc(uid);

  // ---- The signed-in user's info (loaded from Firestore) ----

  /// Name (from sign up). Shown in the home greeting ("مرحبًا، فلان!"). null = unknown.
  String? currentUserName;

  /// Email (from sign up / login). null = unknown.
  String? currentEmail;

  /// Reading voice (from sign up).
  HesakVoice currentVoice = HesakVoice.male;

  /// The name Hesak listens for ("الاسم للنداء"). null = not added yet.
  String? currentCallName;

  /// Voice picked at sign up, kept here until the email is verified
  /// (the profile is saved in Firestore only AFTER verification).
  HesakVoice? _pendingVoice;

  /// True if someone is signed in AND their email is verified.
  bool get isLoggedIn =>
      _auth.currentUser != null && _auth.currentUser!.emailVerified;

  // ---------------------------------------------------------------------
  // Sign up / log in / log out
  // ---------------------------------------------------------------------

  /// Creates a new account and sends the verification email.
  /// The profile (users/{uid}) is saved only after the email is verified.
  Future<AuthResult> signUp({
    required String name,
    required String email,
    required String password,
    required HesakVoice voice,
  }) async {
    try {
      final cred = await _auth.createUserWithEmailAndPassword(
        email: email.trim(),
        password: password,
      );
      final user = cred.user!;

      // Used as %DISPLAY_NAME% inside the verification email.
      await user.updateDisplayName(name.trim());

      // The profile is NOT saved in Firestore yet: only after the user
      // opens the verification link (see checkEmailVerified / logIn).
      _pendingVoice = voice;

      // Send the verification email (in Arabic).
      await _auth.setLanguageCode('ar');
      await user.sendEmailVerification();

      currentUserName = name.trim();
      currentEmail = email.trim();
      currentVoice = voice;
      currentCallName = null;
      notifyListeners();
      return const AuthResult.success();
    } on FirebaseAuthException catch (e) {
      return AuthResult.failure(_arabicError(e.code));
    } catch (e) {
      debugPrint('signUp error: $e');
      return const AuthResult.failure('حدث خطأ، حاول مرة أخرى');
    }
  }

  /// Logs in with email + password.
  /// If the email is not verified yet: sends the link again and returns
  /// emailNotVerified (the login form moves to the "تأكيد البريد" step).
  Future<AuthResult> logIn({
    required String email,
    required String password,
  }) async {
    try {
      final cred = await _auth.signInWithEmailAndPassword(
        email: email.trim(),
        password: password,
      );
      final user = cred.user!;

      if (!user.emailVerified) {
        try {
          await _auth.setLanguageCode('ar');
          await user.sendEmailVerification();
        } catch (_) {
          // e.g. too many requests — the old link still works.
        }
        // Stay signed in, so the "تأكيد البريد" step can check and resend.
        // (isLoggedIn stays false until the email is verified.)
        currentEmail = user.email ?? email.trim();
        return const AuthResult.emailNotVerified();
      }

      await _loadProfile(user);
      return const AuthResult.success();
    } on FirebaseAuthException catch (e) {
      return AuthResult.failure(_arabicError(e.code));
    } catch (e) {
      debugPrint('logIn error: $e');
      return const AuthResult.failure('حدث خطأ، حاول مرة أخرى');
    }
  }

  /// Called by the splash screen when the app opens (and by "تأكيد البريد").
  /// Returns true if the user is still signed in and verified, and loads their info.
  /// Firebase keeps the sign-in on the phone, so the user stays signed in
  /// until "تسجيل الخروج" / حذف الحساب (like other apps).
  Future<bool> restoreSession() async {
    // A verification link is still being checked (it opened the app):
    // wait for it, so this check sees the new "verified" state.
    final Future<void>? linkCheck = _emailLinkCheck;
    if (linkCheck != null) await linkCheck;

    final user = _auth.currentUser;
    if (user == null) return false;
    try {
      await user.reload();
      final fresh = _auth.currentUser;
      if (fresh == null || !fresh.emailVerified) return false;
      await fresh.getIdToken(true); // Fresh token says "verified" (needed by the security rules)
      await _loadProfile(fresh);
      return true;
    } on FirebaseAuthException catch (e) {
      // No internet: trust the sign-in saved on the phone (if it was verified)
      // and load the profile from Firestore's copy on the phone.
      if (e.code == 'network-request-failed' && user.emailVerified) {
        try {
          // Time limit: without internet a missing profile could wait forever.
          await _loadProfile(user).timeout(Duration(seconds: 5));
        } catch (loadError) {
          debugPrint('restoreSession offline profile error: $loadError');
        }
        return true;
      }
      debugPrint('restoreSession error: ${e.code}'); // e.g. the account was deleted / disabled
      return false;
    } catch (e) {
      debugPrint('restoreSession error: $e');
      return false;
    }
  }

  // ---------------------------------------------------------------------
  // After تغيير البريد: show the new email right away
  // ---------------------------------------------------------------------

  /// true = Firebase ended the session and we could not log in again by
  /// ourselves -> the main shell sends the user to تسجيل الدخول.
  final ValueNotifier<bool> sessionEnded = ValueNotifier<bool>(false);

  /// A short message for a toast (e.g. "تم تحديث بريدك الإلكتروني").
  /// The main shell shows it, then sets it back to null.
  final ValueNotifier<String?> accountToast = ValueNotifier<String?>(null);

  /// The current password typed in "تغيير البريد", kept ONLY in memory (never
  /// saved) until the link is opened. Firebase ends the session when the email
  /// changes, so we use it once to log in again with the NEW email by ourselves.
  String? _emailChangePassword;

  /// The new email asked for in "تغيير البريد" (null = none).
  String? _emailChangeTarget;

  void _forgetEmailChange() {
    _emailChangePassword = null;
    _emailChangeTarget = null;
  }

  /// The refresh running right now (so two calls don't log in twice).
  Future<bool>? _refreshRun;

  /// Asks Firebase for the latest account info. Called when the app comes back
  /// from the background, and right after the email-change link is applied.
  /// Returns false when the session ended and the user must log in again.
  /// No internet / other problems -> true (nothing changes).
  Future<bool> refreshAccount() {
    return _refreshRun ??= _refreshAccountNow().whenComplete(() => _refreshRun = null);
  }

  Future<bool> _refreshAccountNow() async {
    // An email-change link may be applying right now: wait for it first.
    final Future<void>? pendingChange = _emailChangeApply;
    if (pendingChange != null) await pendingChange;

    final user = _auth.currentUser;
    if (user == null) return true;
    try {
      await user.reload();
      await user.getIdToken(true); // Fails if Firebase ended the session
      _showNewEmailIfChanged(_auth.currentUser);
      return true;
    } on FirebaseAuthException catch (e) {
      debugPrint('🔴 [account] ${e.code}');
      const sessionEndedCodes = {'user-token-expired', 'invalid-user-token', 'user-not-found', 'user-disabled'};
      if (!sessionEndedCodes.contains(e.code)) return true;
      return _logInAgainAfterEmailChange();
    } catch (e) {
      debugPrint('🔴 [account] $e');
      return true;
    }
  }

  /// The email changed and Firebase ended the session: log in again with the
  /// NEW email + the password typed in "تغيير البريد", so the user stays inside
  /// the app. Not possible (e.g. the app was closed meanwhile) -> log out.
  Future<bool> _logInAgainAfterEmailChange() async {
    final String? email = _emailChangeTarget;
    final String? password = _emailChangePassword;
    _forgetEmailChange();
    if (email != null && password != null) {
      try {
        final cred = await _auth.signInWithEmailAndPassword(email: email, password: password);
        await _loadProfile(cred.user!); // currentEmail + Firestore copy = new email
        debugPrint('🟢 [account] logged in again with the new email');
        accountToast.value = 'تم تحديث بريدك الإلكتروني';
        return true;
      } catch (e) {
        debugPrint('🔴 [account] log in again failed: $e');
      }
    }
    await logOut();
    return false;
  }

  /// Shows the new email in الإعدادات and keeps Firestore's copy in sync.
  void _showNewEmailIfChanged(User? user) {
    final String? newEmail = user?.email;
    // currentEmail == null -> the profile isn't loaded yet (app start): not a change.
    if (user == null || newEmail == null || currentEmail == null || newEmail == currentEmail) return;
    debugPrint('🟢 [account] email changed -> $newEmail');
    currentEmail = newEmail;
    _forgetEmailChange();
    notifyListeners();
    accountToast.value = 'تم تحديث بريدك الإلكتروني';
    unawaited(
      _userDoc(user.uid)
          .update({'email': newEmail})
          .catchError((e) => debugPrint('email sync error: $e')),
    );
  }

  /// Signs the user out and forgets their info on this phone.
  Future<void> logOut() async {
    _forgetEmailChange();
    await _auth.signOut();
    currentUserName = null;
    currentEmail = null;
    currentCallName = null;
    currentVoice = HesakVoice.male;
    notifyListeners();
    // فاتح / داكن stays as it is: the sign-in pages keep the phone's last choice.
  }

  /// Deletes the account FOREVER (الإعدادات > حذف الحساب):
  ///  1) checks the password again (Firebase asks for it before deleting)
  ///  2) deletes everything in Firestore: users/{uid} and its
  ///     userModes, conversations and alerts
  ///  3) deletes the Firebase account itself (the email can sign up again)
  ///  4) deletes the voice messages saved on this phone (hesak_tts folder)
  /// Needs the Firestore security rules to let users delete their own data.
  /// Each Firestore step has a time limit: if the internet drops in the middle,
  /// the window stops waiting and says so (instead of hanging on "deleting").
  Future<AuthResult> deleteAccount({required String password}) async {
    final user = _auth.currentUser;
    if (user == null || user.email == null) {
      return const AuthResult.failure('يرجى تسجيل الدخول أولًا');
    }

    // 1) Password check.
    try {
      await _reauthenticate(user, password);
    } on FirebaseAuthException catch (e) {
      if (e.code == 'wrong-password' || e.code == 'invalid-credential') {
        return const AuthResult.failure('كلمة المرور غير صحيحة');
      }
      return AuthResult.failure(_arabicError(e.code));
    }

    try {
      // 2) The user's data (sub-collections first, then the profile).
      final userDoc = _userDoc(user.uid);
      // Only the collections the app really writes under users/{uid}.
      for (final String name in const [
        'userModes',
        'conversations',
        'alerts',
        'homeAlerts',
      ]) {
        await _deleteCollection(userDoc.collection(name)).timeout(_deleteTimeLimit);
      }
      await userDoc.delete().timeout(_deleteTimeLimit);

      // 3) The account itself.
      await user.delete().timeout(_deleteTimeLimit);
    } on TimeoutException {
      debugPrint('deleteAccount error: timed out (internet dropped?)');
      return const AuthResult.failure('انقطع الاتصال بالإنترنت، حاول مرة أخرى');
    } on FirebaseAuthException catch (e) {
      debugPrint('deleteAccount auth error: ${e.code}');
      return AuthResult.failure(_arabicError(e.code));
    } on FirebaseException catch (e) {
      // e.g. permission-denied = the Firestore security rules don't allow deleting.
      debugPrint('deleteAccount firestore error: ${e.code} ${e.message}');
      return const AuthResult.failure('تعذّر حذف الحساب، حاول مرة أخرى');
    } catch (e) {
      debugPrint('deleteAccount error: $e');
      return const AuthResult.failure('تعذّر حذف الحساب، حاول مرة أخرى');
    }

    // 4) Voice messages saved on this phone (not needed any more).
    await HesakTtsService.instance.deleteAllSavedAudio();

    // Forget everything on this phone (same as تسجيل الخروج).
    await logOut();
    return const AuthResult.success();
  }

  /// How long each delete step may wait for Firebase before giving up.
  static const Duration _deleteTimeLimit = Duration(seconds: 20);

  /// Deletes every document of [collection], 400 at a time (Firestore's limit is 500).
  Future<void> _deleteCollection(CollectionReference<Map<String, dynamic>> collection) async {
    // From the server (not the phone's copy), so nothing is left behind.
    final snapshot = await collection.get(const GetOptions(source: Source.server));
    WriteBatch batch = _db.batch();
    int count = 0;
    for (final doc in snapshot.docs) {
      batch.delete(doc.reference);
      count++;
      if (count == 400) {
        await batch.commit();
        batch = _db.batch();
        count = 0;
      }
    }
    if (count > 0) await batch.commit();
  }

  // ---------------------------------------------------------------------
  // Email verification
  // ---------------------------------------------------------------------

  /// Sends the verification email again.
  Future<AuthResult> resendVerificationEmail() async {
    final user = _auth.currentUser;
    if (user == null) {
      return const AuthResult.failure('يرجى تسجيل الدخول أولًا');
    }
    try {
      await _auth.setLanguageCode('ar');
      await user.sendEmailVerification();
      return const AuthResult.success();
    } on FirebaseAuthException catch (e) {
      return AuthResult.failure(_arabicError(e.code));
    }
  }

  /// Checks with Firebase whether the user opened the verification link.
  /// When verified, the profile is saved in Firestore (users/{uid}) and loaded.
  /// (On the phone the link opens Hesak and is applied in _handleLink below.)
  Future<bool> checkEmailVerified() async {
    final user = _auth.currentUser;
    if (user == null) return false;
    try {
      await user.reload();
      final fresh = _auth.currentUser;
      if (fresh == null || !fresh.emailVerified) return false;
      await fresh.getIdToken(true); // Fresh token says "verified" (needed by the security rules)
      await _loadProfile(fresh); // Creates users/{uid} the first time
      return true;
    } catch (e) {
      debugPrint('checkEmailVerified error: $e');
      return false;
    }
  }

  // ---------------------------------------------------------------------
  // Password reset ("هل نسيت كلمة المرور؟")
  // ---------------------------------------------------------------------

  /// Sends an email with a secure link to choose a new password.
  /// On the phone, the link opens Hesak (see pendingResetCode below).
  Future<AuthResult> sendPasswordResetEmail({required String email}) async {
    try {
      await _auth.setLanguageCode('ar');
      await _auth.sendPasswordResetEmail(
        email: email.trim(),
        // The link in the email opens the Hesak app (not a web page).
        // On a computer (no app) it opens Firebase's page instead.
        actionCodeSettings: ActionCodeSettings(
          url: 'https://hesak-4f175.firebaseapp.com/reset',
          handleCodeInApp: true,
          androidPackageName: 'com.example.hesak',
          androidInstallApp: false,
        ),
      );
      debugPrint('🟢 [reset] email sent with in-app link settings');
      return const AuthResult.success();
    } on FirebaseAuthException catch (e) {
      debugPrint('🔴 [reset] ${e.code} | ${e.message}');
      return AuthResult.failure(_resetEmailError(e.code));
    }
  }

  /// Reset only asks for the email, so an account problem is about the email
  /// alone ("البريد الإلكتروني غير صحيح"), never "... أو كلمة المرور ...".
  String _resetEmailError(String code) {
    switch (code) {
      case 'user-not-found':
      case 'invalid-credential':
      case 'invalid-email':
        return 'البريد الإلكتروني غير صحيح';
      default:
        return _arabicError(code);
    }
  }

  // ---------------------------------------------------------------------
  // Password reset INSIDE the app (the link from the email opens Hesak)
  // ---------------------------------------------------------------------

  /// The secret code from a password-reset link the user opened.
  /// The "new password" screen listens to this: not null = open the screen.
  final ValueNotifier<String?> pendingResetCode = ValueNotifier<String?>(null);

  final AppLinks _appLinks = AppLinks();
  StreamSubscription<Uri>? _linkSubscription;

  /// Call ONCE in main(). Listens for email links that open the app
  /// (also the link that opened a closed app).
  void startListeningForLinks() {
    _linkSubscription ??= _appLinks.uriLinkStream.listen(
      _handleLink,
      onError: (e) => debugPrint('🔴 [link] $e'),
    );
  }

  /// Reads a link that opened the app:
  ///  - password reset: its code goes to [pendingResetCode]
  ///    (which opens the new-password screen).
  ///  - email verification: the email is verified right here, inside the app
  ///    (the result goes to [emailLinkStatus]).
  void _handleLink(Uri uri) {
    // Firebase wraps the real link: .../__/auth/links?link=<real link>
    Uri actionLink = uri;
    final inner = uri.queryParameters['link'];
    if (inner != null) actionLink = Uri.parse(inner);

    final mode = actionLink.queryParameters['mode'];
    final code = actionLink.queryParameters['oobCode'];
    debugPrint('🟢 [link] mode=$mode, hasCode=${code != null}');

    if (mode == 'resetPassword' && code != null) {
      pendingResetCode.value = code;
    } else if (mode == 'verifyEmail' && code != null) {
      _emailLinkCheck = _applyEmailVerification(code);
    } else if ((mode == 'verifyAndChangeEmail' || mode == 'recoverEmail') && code != null) {
      // تغيير البريد: the link from the email opened the app.
      _handleEmailChangeLink(code);
    }
  }

  /// The email-change link being applied right now (null = none).
  Future<void>? _emailChangeApply;

  /// Applies the email-change code (the email changes in Firebase here),
  /// then updates the app right away: new email in الإعدادات + a toast.
  Future<void> _handleEmailChangeLink(String code) async {
    final Future<void> apply = _applyEmailChange(code);
    _emailChangeApply = apply;
    await apply;
    _emailChangeApply = null;
    if (_auth.currentUser == null) return; // Nobody signed in on this phone
    // A refresh that started BEFORE the change would miss it: let it finish first.
    final Future<bool>? running = _refreshRun;
    if (running != null) await running;
    final bool isStillSignedIn = await refreshAccount();
    if (!isStillSignedIn) sessionEnded.value = true;
  }

  Future<void> _applyEmailChange(String code) async {
    try {
      // Which email the account will have after this link (to log in again).
      final info = await _auth.checkActionCode(code);
      final String? linkEmail = info.data['email'] as String?;
      if (linkEmail != null) _emailChangeTarget = linkEmail;
      await _auth.applyActionCode(code);
      debugPrint('🟢 [email change] applied from the link -> $linkEmail');
    } on FirebaseAuthException catch (e) {
      debugPrint('🔴 [email change] ${e.code}'); // e.g. the link was used already
      _forgetEmailChange();
      if (e.code == 'email-already-in-use') {
        // Someone made an account with this email after the link was sent.
        accountToast.value = 'لم يتم تغيير البريد: هذا البريد مسجّل بحساب آخر';
      } else if (e.code == 'expired-action-code' || e.code == 'invalid-action-code') {
        accountToast.value = 'الرابط منتهي أو استُخدم من قبل، اطلب رابطًا جديدًا';
      }
    } catch (e) {
      debugPrint('🔴 [email change] $e');
    }
  }

  // ---------------------------------------------------------------------
  // Email verification INSIDE the app (the link from the email opens Hesak)
  // ---------------------------------------------------------------------

  /// Result of the last verification link that opened the app.
  /// The "تأكيد البريد" step (or the app-wide message) listens to this.
  final ValueNotifier<EmailLinkStatus> emailLinkStatus =
  ValueNotifier<EmailLinkStatus>(EmailLinkStatus.idle);

  /// The verification link being checked right now (null = none).
  Future<void>? _emailLinkCheck;

  /// Verifies the email with the code from the link. Works even if nobody
  /// is signed in on this phone (the code alone is enough for Firebase).
  Future<void> _applyEmailVerification(String code) async {
    emailLinkStatus.value = EmailLinkStatus.verifying;
    try {
      await _auth.applyActionCode(code);
      await _auth.currentUser?.reload(); // So emailVerified is true right away
      debugPrint('🟢 [verify] email verified from the link');
      emailLinkStatus.value = EmailLinkStatus.verified;
    } on FirebaseAuthException catch (e) {
      debugPrint('🔴 [verify] ${e.code}');
      // The link may have been used already (e.g. opened twice):
      // if the email is verified anyway, that's a success.
      bool isVerifiedAnyway = false;
      try {
        await _auth.currentUser?.reload();
        isVerifiedAnyway = _auth.currentUser?.emailVerified ?? false;
      } catch (_) {
        // No internet: keep "failed"; the user can tap "متابعة" later.
      }
      emailLinkStatus.value =
      isVerifiedAnyway ? EmailLinkStatus.verified : EmailLinkStatus.failed;
    } catch (e) {
      debugPrint('🔴 [verify] $e');
      emailLinkStatus.value = EmailLinkStatus.failed;
    } finally {
      _emailLinkCheck = null;
    }
  }

  /// The result was shown to the user: forget it.
  void clearEmailLinkStatus() => emailLinkStatus.value = EmailLinkStatus.idle;

  /// Checks the code from the link.
  /// Returns the account's email, or null if the link expired / was used.
  Future<String?> checkResetCode(String code) async {
    try {
      return await _auth.verifyPasswordResetCode(code);
    } on FirebaseAuthException catch (e) {
      debugPrint('🔴 [reset] ${e.code}');
      return null;
    }
  }

  /// Saves the new password using the code from the link.
  /// Firebase's password policy is checked here too.
  Future<AuthResult> confirmNewPassword({
    required String code,
    required String newPassword,
  }) async {
    // The new password must be different from the old one.
    if (await _isSameAsOldPassword(code: code, password: newPassword)) {
      return const AuthResult.failure('كلمة المرور الجديدة يجب أن تختلف عن القديمة');
    }
    try {
      await _auth.confirmPasswordReset(code: code, newPassword: newPassword);
      pendingResetCode.value = null;
      return const AuthResult.success();
    } on FirebaseAuthException catch (e) {
      return AuthResult.failure(_arabicError(e.code));
    }
  }

  /// true if [password] is the account's OLD password.
  /// How: tries to sign in with it on a separate "check" Firebase app, so
  /// whoever is signed in on this phone is not touched. Signs out right after.
  /// Any other problem (no internet, too many tries...) -> false, so the
  /// normal save goes on and shows its own error if needed.
  Future<bool> _isSameAsOldPassword({
    required String code,
    required String password,
  }) async {
    final email = await checkResetCode(code); // The account's email
    if (email == null) return false;
    try {
      final checkApp = Firebase.apps.any((a) => a.name == 'hesak_password_check')
          ? Firebase.app('hesak_password_check')
          : await Firebase.initializeApp(
        name: 'hesak_password_check',
        options: Firebase.app().options,
      );
      final checkAuth = FirebaseAuth.instanceFor(app: checkApp);
      await checkAuth.signInWithEmailAndPassword(email: email, password: password);
      await checkAuth.signOut();
      return true; // Signed in -> same as the old password
    } on FirebaseAuthException catch (e) {
      debugPrint('🟢 [reset] old-password check: ${e.code}');
      return false; // wrong-password / invalid-credential -> different password
    } catch (e) {
      debugPrint('🔴 [reset] old-password check: $e');
      return false;
    }
  }

  /// The user closed the new-password screen without saving.
  void cancelPasswordReset() => pendingResetCode.value = null;

  // ---------------------------------------------------------------------
  // Call name ("الاسم للنداء")
  // ---------------------------------------------------------------------

  /// Saves the name the app should listen for ("الاسم للنداء"), right away,
  /// also without internet. Used by the call name step after sign up and by
  /// الإعدادات / the mode editor.
  Future<AuthResult> saveCallName({required String callName}) async {
    final user = _auth.currentUser;
    if (user == null) {
      return const AuthResult.failure('يرجى تسجيل الدخول أولًا');
    }
    // First call name ever (sign up, الإعدادات, or "إضافة الاسم" in a mode):
    // "التنبيه عند نداء اسمك" must NOT turn on by itself in the existing modes.
    // It stays off everywhere until the user turns it on in تعديل الوضع.
    if (currentCallName == null) HesakModeStore.instance.turnOffCallNameAlerts();

    // Changes right away (also without internet). Firestore keeps the change
    // on the phone and sends it to Firebase when the internet is back.
    currentCallName = callName.trim();
    notifyListeners();
    unawaited(
      _userDoc(user.uid).update({
        'nameRecognition': {
          'enabled': true,
          'name': callName.trim(), // One call name (a String, not a list)
          'updatedAt': FieldValue.serverTimestamp(),
        },
      }).catchError((e) => debugPrint('saveCallName error: $e')),
    );
    return const AuthResult.success();
  }

  // ---------------------------------------------------------------------
  // Account settings (الإعدادات)
  // ---------------------------------------------------------------------

  /// Changes the user's name (right away, also without internet).
  Future<AuthResult> updateName({required String name}) async {
    final user = _auth.currentUser;
    if (user == null) {
      return const AuthResult.failure('يرجى تسجيل الدخول أولًا');
    }
    // Changes right away (also without internet), like نوع الصوت.
    // Firestore sends it to Firebase when the internet is back.
    currentUserName = name.trim();
    notifyListeners();
    unawaited(
      _userDoc(user.uid)
          .update({'displayName': name.trim()})
          .catchError((e) => debugPrint('updateName error: $e')),
    );
    // The name inside the verification emails (needs internet; not important offline).
    unawaited(user.updateDisplayName(name.trim()).catchError((e) => debugPrint('updateDisplayName error: $e')));
    return const AuthResult.success();
  }

  /// Changes the reading voice (saved right away, no loading).
  void updateVoice(HesakVoice voice) {
    if (voice == currentVoice) return;
    currentVoice = voice;
    notifyListeners();

    final user = _auth.currentUser;
    if (user == null) return;
    unawaited(
      _userDoc(user.uid)
          .update({'settings.ttsVoice': voice.name})
          .catchError((e) => debugPrint('updateVoice error: $e')),
    );
  }

  /// Changes the appearance (فاتح / داكن) right away, and saves it in
  /// users/{uid}.settings.appearance ("light" / "dark"), so it comes back
  /// after a new login or on another phone.
  void updateAppearance(HesakAppearance appearance) {
    final theme = HesakThemeController.instance;
    if (appearance == theme.appearance) return;
    theme.setAppearance(appearance);

    final user = _auth.currentUser;
    if (user == null) return;
    unawaited(
      _userDoc(user.uid)
          .update({'settings.appearance': appearance.name})
          .catchError((e) => debugPrint('updateAppearance error: $e')),
    );
  }

  /// Changes the password. The current password is checked first.
  Future<AuthResult> changePassword({
    required String currentPassword,
    required String newPassword,
  }) async {
    final user = _auth.currentUser;
    if (user == null || user.email == null) {
      return const AuthResult.failure('يرجى تسجيل الدخول أولًا');
    }
    try {
      await _reauthenticate(user, currentPassword);
    } on FirebaseAuthException catch (e) {
      return AuthResult.failure(_wrongCurrentPassword(e.code));
    }
    try {
      await user.updatePassword(newPassword);
      return const AuthResult.success();
    } on FirebaseAuthException catch (e) {
      return AuthResult.failure(_arabicError(e.code));
    }
  }

  /// Starts changing the email: sends a confirmation link to the NEW email.
  /// The email only changes after the user opens that link (keeps the account safe).
  /// Firestore's copy of the email is updated automatically on the next login.
  Future<AuthResult> requestEmailChange({
    required String newEmail,
    required String currentPassword,
  }) async {
    final user = _auth.currentUser;
    if (user == null || user.email == null) {
      return const AuthResult.failure('يرجى تسجيل الدخول أولًا');
    }
    try {
      await _reauthenticate(user, currentPassword);
    } on FirebaseAuthException catch (e) {
      return AuthResult.failure(_wrongCurrentPassword(e.code));
    }
    // Refuse an email that already has an account (Firebase doesn't refuse
    // it by itself when sending the link). Works because "Email enumeration
    // protection" is OFF in Firebase Console (Authentication > Settings).
    if (await _emailHasAccount(newEmail.trim())) {
      return const AuthResult.failure('هذا البريد الإلكتروني مسجّل بحساب آخر');
    }
    try {
      await _auth.setLanguageCode('ar');
      await user.verifyBeforeUpdateEmail(newEmail.trim());
      // Kept in memory only, to log in again by ourselves after the link.
      _emailChangeTarget = newEmail.trim();
      _emailChangePassword = currentPassword;
      return const AuthResult.success();
    } on FirebaseAuthException catch (e) {
      return AuthResult.failure(_arabicError(e.code));
    }
  }

  // ---------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------

  /// true if [email] already has a Hesak account (verified or not).
  /// How: on the separate "check" Firebase app (whoever is signed in on this
  /// phone is not touched), tries to CREATE an account with this email:
  ///  - Firebase says "email-already-in-use" -> the email has an account.
  ///  - It works -> the email is free: the test account is deleted right away.
  /// Firebase always gives this answer (also with Email enumeration protection).
  /// Other problems (no internet...) -> false, and Firebase still refuses it
  /// later when the link is opened (see _applyEmailChange).
  Future<bool> _emailHasAccount(String email) async {
    final checkAuth = FirebaseAuth.instanceFor(app: await _checkApp());
    try {
      final cred = await checkAuth.createUserWithEmailAndPassword(
        email: email,
        // Strong random password (passes the password policy). Never used.
        password: 'Hk!${DateTime.now().microsecondsSinceEpoch}aZ9',
      );
      await cred.user?.delete(); // Free email: remove the test account now
      debugPrint('🟢 [email change] account check: email is free');
      return false;
    } on FirebaseAuthException catch (e) {
      debugPrint('🟢 [email change] account check: ${e.code}');
      return e.code == 'email-already-in-use';
    } catch (e) {
      debugPrint('🔴 [email change] account check: $e');
      return false;
    } finally {
      try {
        await checkAuth.signOut();
      } catch (_) {}
    }
  }

  /// A second Firebase app used only for checks (old password, email taken),
  /// so the signed-in user on this phone never changes.
  Future<FirebaseApp> _checkApp() async {
    const name = 'hesak_password_check';
    return Firebase.apps.any((a) => a.name == name)
        ? Firebase.app(name)
        : await Firebase.initializeApp(name: name, options: Firebase.app().options);
  }

  /// Reads users/{uid} from Firestore into the fields above.
  Future<void> _loadProfile(User user) async {
    final doc = _userDoc(user.uid);
    final snap = await doc.get();
    final data = snap.data();

    if (data == null) {
      // First time after verification (or profile missing): create it now.
      await doc.set({
        'displayName': user.displayName ?? '',
        'email': user.email ?? '',
        'createdAt': FieldValue.serverTimestamp(),
        'settings': {
          'ttsVoice': (_pendingVoice ?? HesakVoice.male).name,
            'vibrationEnabled': true,
          'notificationsEnabled': true,
          'currentModeId': 'general',
        },
      });
      // The 3 built-in modes are saved in users/{uid}/userModes too.
      await HesakModeStore.instance.saveDefaultModesIfMissing(user.uid);
    } else if (user.email != null && data['email'] != user.email) {
      // The email was changed with requestEmailChange: keep Firestore in sync.
      await doc.update({'email': user.email});
    }

    final settings = data?['settings'] as Map<String, dynamic>?;
    final nameRecognition = data?['nameRecognition'] as Map<String, dynamic>?;
    // nameRecognition.name (String). Older accounts saved it as a list
    // "names": read the first one, it becomes "name" on the next change.
    final savedCallName = nameRecognition?['name'];
    final oldNames = nameRecognition?['names'];
    final String? callName = savedCallName is String
        ? savedCallName
        : (oldNames is List && oldNames.isNotEmpty && oldNames.first is String)
        ? oldNames.first as String
        : null;

    currentUserName = (data?['displayName'] as String?) ?? user.displayName;
    currentEmail = user.email;
    currentVoice = settings == null
        ? (_pendingVoice ?? HesakVoice.male)
        : (settings['ttsVoice'] == HesakVoice.female.name ? HesakVoice.female : HesakVoice.male);
    _pendingVoice = null;
    currentCallName = (callName != null && callName.trim().isNotEmpty) ? callName : null;
    notifyListeners();

    // فاتح / داكن saved in the account (follows the user to another phone).
    // Not saved yet -> keep the phone's current choice.
    final savedAppearance = settings?['appearance'];
    if (savedAppearance == HesakAppearance.dark.name) {
      HesakThemeController.instance.setAppearance(HesakAppearance.dark);
    } else if (savedAppearance == HesakAppearance.light.name) {
      HesakThemeController.instance.setAppearance(HesakAppearance.light);
    }
  }

  /// Checks the current password again (Firebase requires it before
  /// changing the password or the email).
  Future<void> _reauthenticate(User user, String currentPassword) {
    final credential = EmailAuthProvider.credential(
      email: user.email!,
      password: currentPassword,
    );
    return user.reauthenticateWithCredential(credential);
  }

  /// The message for a failed password check ("كلمة المرور الحالية غير صحيحة").
  String _wrongCurrentPassword(String code) {
    if (code == 'wrong-password' || code == 'invalid-credential') {
      return 'كلمة المرور الحالية غير صحيحة';
    }
    return _arabicError(code);
  }

  /// Turns Firebase error codes into Arabic messages for the user.
  String _arabicError(String code) {
    switch (code) {
      case 'email-already-in-use':
        return 'هذا البريد الإلكتروني مسجّل بحساب آخر';
      case 'invalid-email':
        return 'البريد الإلكتروني غير صحيح';
      case 'weak-password':
        return 'كلمة المرور ضعيفة، اختر كلمة أقوى';
      case 'password-does-not-meet-requirements':
        return 'كلمة المرور يجب أن تحتوي على 8 خانات على الأقل، وحرف إنجليزي كبير وصغير، ورقم، ورمز خاص';
      case 'user-not-found':
      case 'wrong-password':
      case 'invalid-credential':
        return 'البريد الإلكتروني أو كلمة المرور غير صحيحة';
      case 'user-disabled':
        return 'تم إيقاف هذا الحساب';
      case 'too-many-requests':
        return 'محاولات كثيرة، حاول مرة أخرى بعد قليل';
      case 'network-request-failed':
        return 'تحقق من اتصالك بالإنترنت';
      case 'expired-action-code':
      case 'invalid-action-code':
        return 'الرابط منتهي أو استُخدم من قبل، اطلب رابطًا جديدًا';
      case 'requires-recent-login':
        return 'يرجى تسجيل الدخول مرة أخرى ثم المحاولة';
      default:
        return 'حدث خطأ، حاول مرة أخرى';
    }
  }
}