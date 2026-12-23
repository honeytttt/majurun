import { initializeTestEnvironment, assertSucceeds, assertFails } from '@firebase/rules-unit-testing';
import {
  doc, getDoc, setDoc, updateDoc, deleteDoc, addDoc, collection, getDocs, query, where,
  writeBatch, serverTimestamp, increment, runTransaction, deleteField,
} from 'firebase/firestore';
import { readFileSync } from 'node:fs';

const env = await initializeTestEnvironment({
  projectId: 'demo-majurun-rules',
  firestore: { rules: readFileSync(process.argv[2], 'utf8'), host: '127.0.0.1', port: 8181 },
});

let pass = 0, fail = 0;
async function t(name, fn) {
  try { await fn(); pass++; console.log('  ok  ', name); }
  catch (e) { fail++; console.log('  FAIL', name, '—', e.message.split('\n')[0]); }
}
const A = 'alice', B = 'bob', C = 'carol';
const db = (uid) => env.authenticatedContext(uid).firestore();
const anon = () => env.unauthenticatedContext().firestore();
const admin = () => env.authenticatedContext('adm', { admin: true }).firestore();

async function seed() {
  await env.clearFirestore();
  await env.withSecurityRulesDisabled(async (ctx) => {
    const f = ctx.firestore();
    for (const u of [A, B, C]) await setDoc(doc(f, 'users', u), { displayName: u, email: `${u}@x.com` });
    await setDoc(doc(f, 'users', A, 'training_history', 'r1'), { distanceKm: 5, completedAt: new Date() });
    await setDoc(doc(f, 'users', A, 'goals', 'g1'), { target: 10 });
    await setDoc(doc(f, 'users', A, 'shoes', 's1'), { name: 'x' });
    await setDoc(doc(f, 'users', A, 'routes', 'p1'), { name: 'home loop' });
    await setDoc(doc(f, 'users', A, 'runHistory', 'h1'), { km: 1 });
    await setDoc(doc(f, 'users', A, 'followers', B), { at: 1 });
    await setDoc(doc(f, 'users', A, 'following', B), { at: 1 });
    await setDoc(doc(f, 'posts', 'pA'), { userId: A, content: 'hi', createdAt: 1 });
    await setDoc(doc(f, 'posts', 'pA', 'comments', 'cB'), { userId: B, content: 'nice', createdAt: 1 });
    await setDoc(doc(f, 'posts', 'pB'), { userId: B, content: 'yo', createdAt: 1 });
    await setDoc(doc(f, 'posts', 'pB', 'comments', 'cC'), { userId: C, content: 'c', createdAt: 1 });
    await setDoc(doc(f, 'conversations', 'cv1'), { participants: [A, B] });
    await setDoc(doc(f, 'conversations', 'cv1', 'messages', 'm1'), { senderId: B, text: 'hey' });
    await setDoc(doc(f, 'conversations', 'cv2'), { participants: [B, C] });
    await setDoc(doc(f, 'conversations', 'cv2', 'messages', 'm2'), { senderId: B, text: 'x' });
    await setDoc(doc(f, 'runs', 'legacyA'), { userId: A, startTime: new Date() });
    await setDoc(doc(f, 'runs', 'legacyB'), { userId: B, startTime: new Date() });
    await setDoc(doc(f, 'liveTracking', 'ltA'), { userId: A });
    await setDoc(doc(f, 'liveTracking', 'ltB'), { userId: B });
    await setDoc(doc(f, 'sosAlerts', 'sosA'), { userId: A });
    await setDoc(doc(f, 'clubs', 'club1'), { name: 'Club', ownerId: B, memberCount: 1, isPrivate: false });
    await setDoc(doc(f, 'clubs', 'club1', 'members', B), { userId: B, role: 'owner', weeklyKm: 0 });
    await setDoc(doc(f, 'users', B, 'clubs', 'club1'), { joinedAt: 1 });
    await setDoc(doc(f, 'races', 'race1'), { name: 'R', participantCount: 0 });
    await setDoc(doc(f, 'segments', 'seg1'), { name: 'S', effortCount: 0, createdBy: 'adm' });
    await setDoc(doc(f, 'routes', 'pub1'), { creatorId: B, useCount: 1, rating: 0, ratingCount: 0 });
    await setDoc(doc(f, 'challenges', 'ch1'), { title: 'C' });
    await setDoc(doc(f, 'dailyContent', '2026-12-23'), { motivationalPosted: false });
  });
}

// ── Existing behaviour that must NOT change ─────────────────────────────────
await seed();
console.log('Regression (unchanged behaviour)');
await t('anyone signed in can read another user profile doc', () => assertSucceeds(getDoc(doc(db(B), 'users', A))));
await t('signed-out cannot read a profile', () => assertFails(getDoc(doc(anon(), 'users', A))));
await t('cannot self-grant Pro', () => assertFails(updateDoc(doc(db(A), 'users', A), { isPro: true })));
await t('can set isPro false', () => assertSucceeds(updateDoc(doc(db(A), 'users', A), { isPro: false })));
await t('cannot edit another user profile', () => assertFails(updateDoc(doc(db(B), 'users', A), { displayName: 'x' })));
await t('followers list still readable by others', () => assertSucceeds(getDocs(collection(db(C), 'users', A, 'followers'))));
await t('B can follow A (own follower doc)', () => assertSucceeds(setDoc(doc(db(C), 'users', A, 'followers', C), { at: 1 })));
await t('C cannot remove B from A followers', () => assertFails(deleteDoc(doc(db(C), 'users', A, 'followers', B))));
await t('owner writes own run', () => assertSucceeds(setDoc(doc(db(A), 'users', A, 'training_history', 'r2'), { distanceKm: 3 })));
await t('comment author deletes own comment', () => assertSucceeds(deleteDoc(doc(db(C), 'posts', 'pB', 'comments', 'cC'))));
await t('stranger cannot delete a comment on someone else post', async () => {
  await env.withSecurityRulesDisabled((c) => setDoc(doc(c.firestore(), 'posts', 'pB', 'comments', 'cC'), { userId: C, content: 'c', createdAt: 1 }));
  return assertFails(deleteDoc(doc(db(A), 'posts', 'pB', 'comments', 'cC')));
});
await t('non-participant cannot read DM', () => assertFails(getDoc(doc(db(C), 'conversations', 'cv1', 'messages', 'm1'))));
await t('dailyContent stays denied', () => assertFails(setDoc(doc(db(A), 'dailyContent', '2026-12-23'), { motivationalPosted: true }, { merge: true })));

// ── Privacy ─────────────────────────────────────────────────────────────────
console.log('Privacy (owner-only)');
for (const [col, id] of [['training_history', 'r1'], ['goals', 'g1'], ['shoes', 's1'], ['routes', 'p1'], ['runHistory', 'h1']]) {
  await t(`others cannot read ${col}`, () => assertFails(getDoc(doc(db(B), 'users', A, col, id))));
  await t(`owner reads ${col}`, () => assertSucceeds(getDoc(doc(db(A), 'users', A, col, id))));
}
await t('admin reads training_history', () => assertSucceeds(getDoc(doc(admin(), 'users', A, 'training_history', 'r1'))));
await t('others cannot list training_history', () => assertFails(getDocs(collection(db(B), 'users', A, 'training_history'))));

// ── Per-user private subcollections ─────────────────────────────────────────
console.log('Per-user subcollections');
for (const col of ['achievements', 'personalRecords', 'durationRecords', 'milestones', 'puzzleStats', 'triviaStats', 'completedChallenges', 'joinedChallenges', 'segmentPRs', 'routeRatings']) {
  await t(`owner writes+reads ${col}`, async () => {
    await assertSucceeds(setDoc(doc(db(A), 'users', A, col, 'x'), { v: 1 }));
    await assertSucceeds(getDoc(doc(db(A), 'users', A, col, 'x')));
  });
  await t(`others denied ${col}`, async () => {
    await assertFails(getDoc(doc(db(B), 'users', A, col, 'x')));
    await assertFails(setDoc(doc(db(B), 'users', A, col, 'y'), { v: 1 }));
  });
}
await t('unknown subcollection still denied', () => assertFails(setDoc(doc(db(A), 'users', A, 'randomStuff', 'x'), { v: 1 })));

// ── Private profile (phone / dob / gender) ──────────────────────────────────
console.log('Private profile');
await t('owner writes settings/private', () => assertSucceeds(setDoc(doc(db(A), 'users', A, 'settings', 'private'), { phoneNumber: '+65 1234', dob: '1990-01-01', gender: 'm' })));
await t('others cannot read settings/private', () => assertFails(getDoc(doc(db(B), 'users', A, 'settings', 'private'))));
await t('owner reads settings/private', () => assertSucceeds(getDoc(doc(db(A), 'users', A, 'settings', 'private'))));
await t('migration: owner removes email/phone/dob + sets profileComplete', () => assertSucceeds(updateDoc(doc(db(A), 'users', A), { email: deleteField(), phoneNumber: deleteField(), dob: deleteField(), gender: deleteField(), profileComplete: true })));
await t('migration write cannot sneak in Pro', () => assertFails(updateDoc(doc(db(A), 'users', A), { email: deleteField(), isPro: true })));

// ── Reports ─────────────────────────────────────────────────────────────────
console.log('Reports');
const rep = (uid, extra = {}) => ({ type: 'post', reporterId: uid, targetId: 'pB', reason: 'Spam', status: 'pending', createdAt: serverTimestamp(), ...extra });
await t('user files a post report', () => assertSucceeds(addDoc(collection(db(A), 'reports'), rep(A))));
await t('user files a user report', () => assertSucceeds(addDoc(collection(db(A), 'reports'), rep(A, { type: 'user' }))));
await t('user files a message report', () => assertSucceeds(addDoc(collection(db(A), 'reports'), rep(A, { type: 'message' }))));
await t('cannot report as someone else', () => assertFails(addDoc(collection(db(A), 'reports'), rep(B))));
await t('cannot pre-resolve a report', () => assertFails(addDoc(collection(db(A), 'reports'), rep(A, { status: 'resolved' }))));
await t('users cannot read reports', () => assertFails(getDocs(collection(db(A), 'reports'))));
await t('admin reads reports', () => assertSucceeds(getDocs(collection(admin(), 'reports'))));
await t('signed-out cannot report', () => assertFails(addDoc(collection(anon(), 'reports'), rep('x'))));

// ── Clubs (mirrors club_service.dart) ───────────────────────────────────────
console.log('Clubs');
await t('create club batch (club + owner member + index)', async () => {
  const f = db(A); const b = writeBatch(f);
  b.set(doc(f, 'clubs', 'clubA'), { name: 'A Club', ownerId: A, memberCount: 1, isPrivate: false, createdAt: serverTimestamp() });
  b.set(doc(f, 'clubs', 'clubA', 'members', A), { userId: A, role: 'owner', weeklyKm: 0 });
  b.set(doc(f, 'users', A, 'clubs', 'clubA'), { joinedAt: serverTimestamp() });
  return assertSucceeds(b.commit());
});
await t('cannot create a club owned by someone else', () => assertFails(setDoc(doc(db(A), 'clubs', 'clubX'), { name: 'x', ownerId: B, memberCount: 1 })));
await t('cannot join as owner of an existing club', () => assertFails(setDoc(doc(db(C), 'clubs', 'club1', 'members', C), { userId: C, role: 'owner' })));
await t('join club batch (member + count+1 + index)', async () => {
  const f = db(C); const b = writeBatch(f);
  b.set(doc(f, 'clubs', 'club1', 'members', C), { userId: C, role: 'member', weeklyKm: 2 });
  b.update(doc(f, 'clubs', 'club1'), { memberCount: increment(1) });
  b.set(doc(f, 'users', C, 'clubs', 'club1'), { joinedAt: serverTimestamp() });
  return assertSucceeds(b.commit());
});
await t('member cannot jump memberCount by 5', () => assertFails(updateDoc(doc(db(C), 'clubs', 'club1'), { memberCount: increment(5) })));
await t('member cannot rename club', () => assertFails(updateDoc(doc(db(C), 'clubs', 'club1'), { name: 'pwned' })));
await t('owner renames club', () => assertSucceeds(updateDoc(doc(db(B), 'clubs', 'club1'), { name: 'New' })));
await t('owner cannot transfer ownerId', () => assertFails(updateDoc(doc(db(B), 'clubs', 'club1'), { ownerId: C })));
await t('run completed: weeklyKm + weeklyKmTotal', async () => {
  const f = db(C); const b = writeBatch(f);
  b.update(doc(f, 'clubs', 'club1', 'members', C), { weeklyKm: increment(5) });
  b.update(doc(f, 'clubs', 'club1'), { weeklyKmTotal: increment(5) });
  return assertSucceeds(b.commit());
});
await t('cannot edit another member weeklyKm', () => assertFails(updateDoc(doc(db(C), 'clubs', 'club1', 'members', B), { weeklyKm: 99 })));
await t('member cannot promote self to owner', () => assertFails(updateDoc(doc(db(C), 'clubs', 'club1', 'members', C), { role: 'owner' })));
await t('leaderboard readable', () => assertSucceeds(getDocs(collection(db(A), 'clubs', 'club1', 'members'))));
await t('leave club batch', async () => {
  const f = db(C); const b = writeBatch(f);
  b.delete(doc(f, 'clubs', 'club1', 'members', C));
  b.update(doc(f, 'clubs', 'club1'), { memberCount: increment(-1) });
  b.delete(doc(f, 'users', C, 'clubs', 'club1'));
  return assertSucceeds(b.commit());
});
await t('non-owner cannot delete club', () => assertFails(deleteDoc(doc(db(C), 'clubs', 'club1'))));
await t('owner deletes club incl. members + their index', async () => {
  await env.withSecurityRulesDisabled(async (c) => {
    await setDoc(doc(c.firestore(), 'clubs', 'club1', 'members', C), { userId: C, role: 'member' });
    await setDoc(doc(c.firestore(), 'users', C, 'clubs', 'club1'), { joinedAt: 1 });
  });
  const f = db(B); const b = writeBatch(f);
  for (const m of [B, C]) { b.delete(doc(f, 'clubs', 'club1', 'members', m)); b.delete(doc(f, 'users', m, 'clubs', 'club1')); }
  await assertSucceeds(b.commit());
  return assertSucceeds(deleteDoc(doc(f, 'clubs', 'club1')));
});
await t('stranger cannot delete someone else club index', () => assertFails(deleteDoc(doc(db(C), 'users', A, 'clubs', 'clubA'))));

// ── Races ───────────────────────────────────────────────────────────────────
console.log('Races');
await t('register (transaction: entry + count+1)', () => { const f = db(A); return assertSucceeds(runTransaction(f, async (tx) => {
  const e = doc(f, 'races', 'race1', 'entries', A);
  await tx.get(e);
  tx.set(e, { userId: A, displayName: A, photoUrl: '', bestTimeSeconds: 0, achievedAt: serverTimestamp(), registeredAt: serverTimestamp() });
  tx.update(doc(f, 'races', 'race1'), { participantCount: increment(1) });
})); });
await t('submit time (merge)', () => assertSucceeds(setDoc(doc(db(A), 'races', 'race1', 'entries', A), { bestTimeSeconds: 1500, achievedAt: serverTimestamp() }, { merge: true })));
await t('cannot write someone else entry', () => assertFails(setDoc(doc(db(A), 'races', 'race1', 'entries', B), { bestTimeSeconds: 1 })));
await t('user cannot create a race', () => assertFails(setDoc(doc(db(A), 'races', 'r2'), { name: 'x' })));
await t('user cannot edit race name', () => assertFails(updateDoc(doc(db(A), 'races', 'race1'), { name: 'x' })));
await t('admin creates a race', () => assertSucceeds(setDoc(doc(admin(), 'races', 'r3'), { name: 'x', participantCount: 0 })));
await t('race list readable', () => assertSucceeds(getDocs(collection(db(B), 'races'))));

// ── Segments ────────────────────────────────────────────────────────────────
console.log('Segments');
await t('user saves own effort', () => assertSucceeds(setDoc(doc(db(A), 'segments', 'seg1', 'efforts', A), { userId: A, bestTimeSeconds: 100 })));
await t('user updates segment record fields', () => assertSucceeds(updateDoc(doc(db(A), 'segments', 'seg1'), { effortCount: increment(1), recordSeconds: 100, recordHolderUid: A, recordHolderName: A })));
await t('user cannot rename segment', () => assertFails(updateDoc(doc(db(A), 'segments', 'seg1'), { name: 'x' })));
await t('user cannot create segment', () => assertFails(setDoc(doc(db(A), 'segments', 'seg2'), { name: 'x' })));
await t('admin creates segment', () => assertSucceeds(addDoc(collection(admin(), 'segments'), { name: 'x' })));
await t('attempt as self', () => assertSucceeds(addDoc(collection(db(A), 'segments', 'seg1', 'attempts'), { userId: A, timeSeconds: 100 })));
await t('attempt as someone else denied', () => assertFails(addDoc(collection(db(A), 'segments', 'seg1', 'attempts'), { userId: B, timeSeconds: 1 })));
await t('cannot write another user effort', () => assertFails(setDoc(doc(db(A), 'segments', 'seg1', 'efforts', B), { bestTimeSeconds: 1 })));

// ── Public routes ───────────────────────────────────────────────────────────
console.log('Public routes');
await t('publish own route', () => assertSucceeds(setDoc(doc(db(A), 'routes', 'pubA'), { creatorId: A, useCount: 1, rating: 0, ratingCount: 0 })));
await t('cannot publish as someone else', () => assertFails(setDoc(doc(db(A), 'routes', 'pubX'), { creatorId: B })));
await t('anyone bumps useCount', () => assertSucceeds(updateDoc(doc(db(C), 'routes', 'pub1'), { useCount: increment(1) })));
await t('anyone rates', () => assertSucceeds(updateDoc(doc(db(C), 'routes', 'pub1'), { rating: 4, ratingCount: 1 })));
await t('stranger cannot rename route', () => assertFails(updateDoc(doc(db(C), 'routes', 'pub1'), { name: 'x' })));
await t('stranger cannot delete route', () => assertFails(deleteDoc(doc(db(C), 'routes', 'pub1'))));
await t('creator deletes route', () => assertSucceeds(deleteDoc(doc(db(B), 'routes', 'pub1'))));
await t('deleting a non-existent public copy is a no-op', () => assertSucceeds(deleteDoc(doc(db(A), 'routes', 'neverPublic'))));

// ── Challenge leaderboard ───────────────────────────────────────────────────
console.log('Challenge leaderboard');
await t('own leaderboard entry', () => assertSucceeds(setDoc(doc(db(A), 'challenges', 'ch1', 'leaderboard', A), { value: 12.5, updatedAt: serverTimestamp() })));
await t('cannot write another entry', () => assertFails(setDoc(doc(db(A), 'challenges', 'ch1', 'leaderboard', B), { value: 1, updatedAt: serverTimestamp() })));
await t('extra fields rejected', () => assertFails(setDoc(doc(db(A), 'challenges', 'ch1', 'leaderboard', A), { value: 1, displayName: 'x' })));
await t('leaderboard readable', () => assertSucceeds(getDocs(collection(db(B), 'challenges', 'ch1', 'leaderboard'))));

// ── Legacy / location collections ───────────────────────────────────────────
console.log('Legacy runs / live tracking / SOS');
await t('owner queries own legacy runs', () => assertSucceeds(getDocs(query(collection(db(A), 'runs'), where('userId', '==', A)))));
await t('cannot query others legacy runs', () => assertFails(getDocs(query(collection(db(A), 'runs'), where('userId', '==', B)))));
await t('cannot create legacy run (unchanged)', () => assertFails(addDoc(collection(db(A), 'runs'), { userId: A })));
await t('live tracking: cannot create', () => assertFails(addDoc(collection(db(A), 'liveTracking'), { userId: A })));
await t('live tracking: cannot read others', () => assertFails(getDoc(doc(db(A), 'liveTracking', 'ltB'))));
await t('SOS: cannot create', () => assertFails(addDoc(collection(db(A), 'sosAlerts'), { userId: A })));

// ── Full account deletion (mirrors account_deletion_service.dart) ───────────
console.log('Account deletion (as Alice)');
await seed();
await t('Alice deletes ALL her data in one pass', async () => {
  const f = db(A); const refs = [];
  const q = async (qq) => (await getDocs(qq)).docs.map((d) => d.ref);
  refs.push(...await q(query(collection(f, 'runs'), where('userId', '==', A))));
  for (const p of (await getDocs(query(collection(f, 'posts'), where('userId', '==', A)))).docs) {
    refs.push(...await q(collection(f, 'posts', p.id, 'comments'))); refs.push(p.ref);
  }
  for (const c of (await getDocs(query(collection(f, 'conversations'), where('participants', 'array-contains', A)))).docs) {
    refs.push(...await q(collection(f, 'conversations', c.id, 'messages'))); refs.push(c.ref);
  }
  refs.push(...await q(collection(f, 'notifications', A, 'items')));
  for (const sub of ['followers', 'following', 'dailyChallenges', 'savedPosts', 'training_history', 'weeklyChallenges', 'monthlyChallenges', 'clubs']) {
    refs.push(...await q(collection(f, 'users', A, sub)));
  }
  refs.push(doc(f, 'users', A, 'settings', 'notifications'));
  refs.push(...await q(query(collection(f, 'liveTracking'), where('userId', '==', A))));
  refs.push(...await q(query(collection(f, 'sosAlerts'), where('userId', '==', A))));
  refs.push(doc(f, 'users', A));
  const b = writeBatch(f); refs.forEach((r) => b.delete(r));
  await assertSucceeds(b.commit());
  if (refs.length !== 12) throw new Error('expected 12 docs, got ' + refs.length);
});
await t('…and nothing of Alice remains', async () => {
  await env.withSecurityRulesDisabled(async (c) => {
    const f = c.firestore();
    for (const p of [['users', A], ['posts', 'pA'], ['posts', 'pA', 'comments', 'cB'], ['conversations', 'cv1'], ['runs', 'legacyA'], ['liveTracking', 'ltA'], ['sosAlerts', 'sosA']]) {
      if ((await getDoc(doc(f, ...p))).exists()) throw new Error('still exists: ' + p.join('/'));
    }
    if (!(await getDoc(doc(f, 'users', B))).exists()) throw new Error('Bob was deleted!');
    if (!(await getDoc(doc(f, 'conversations', 'cv2'))).exists()) throw new Error('unrelated conversation deleted!');
  });
});
await t('Alice cannot delete Bob profile', () => assertFails(deleteDoc(doc(db(A), 'users', B))));
await t('Alice cannot delete a thread she is not in', () => assertFails(deleteDoc(doc(db(A), 'conversations', 'cv2', 'messages', 'm2'))));

console.log(`\n${pass} passed, ${fail} failed`);
await env.cleanup();
process.exit(fail ? 1 : 0);
