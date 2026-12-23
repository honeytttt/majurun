import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

/// Personal details other users must never see.
///
/// `users/{uid}` is readable by every signed-in user (profiles, feed,
/// followers need it), so phone number, date of birth and gender live in
/// `users/{uid}/settings/private` instead — the `settings` rule is
/// owner/admin-only. Email is not stored in Firestore at all: the app reads
/// it from Firebase Auth.
class PrivateProfileService {
  PrivateProfileService._();

  static const List<String> privateFields = ['phoneNumber', 'dob', 'gender'];

  static DocumentReference<Map<String, dynamic>> _ref(String uid) =>
      FirebaseFirestore.instance.collection('users').doc(uid).collection('settings').doc('private');

  static Future<void> save(String uid, Map<String, dynamic> fields) =>
      _ref(uid).set(fields, SetOptions(merge: true));

  static Future<Map<String, dynamic>> load(String uid) async =>
      (await _ref(uid).get()).data() ?? {};

  /// Moves email/phone/dob/gender off the public profile of the signed-in
  /// user (accounts created before this build). Idempotent and best-effort:
  /// does nothing once the public doc is clean; a failure retries next launch.
  ///
  /// Sets `profileComplete: true` in the same write that removes `dob`, because
  /// AuthWrapper treats "has dob" as "onboarding done" for pre-224 accounts —
  /// removing dob alone would send them back to onboarding.
  static Future<void> migrateFromPublicProfile(String uid) async {
    try {
      final userRef = FirebaseFirestore.instance.collection('users').doc(uid);
      final data = (await userRef.get()).data();
      if (data == null) return;
      final toMove = <String, dynamic>{
        for (final k in privateFields)
          if (data[k] != null && data[k] != '') k: data[k],
      };
      final dirty = data.containsKey('email') || privateFields.any(data.containsKey);
      if (!dirty) return;
      if (toMove.isNotEmpty) await save(uid, toMove); // copy first, then remove
      await userRef.update({
        if (data['dob'] != null) 'profileComplete': true,
        'email': FieldValue.delete(),
        for (final k in privateFields) k: FieldValue.delete(),
      });
      debugPrint('🔒 Moved private profile fields off the public profile');
    } catch (e) {
      debugPrint('⚠️ private profile migration skipped: $e');
    }
  }
}
