# Firestore rules tests

Emulator tests for `firestore.rules` (107 cases: regression, privacy, reports,
clubs, races, segments, public routes, leaderboards, full account deletion).

```
cd tool/firestore_rules_test
npm init -y && npm i @firebase/rules-unit-testing@4 firebase@11 firebase-tools@13
npx firebase emulators:exec --only firestore --project demo-majurun-rules \
  "node test.mjs ../../firestore.rules"
```

Uses port 8181 and a `demo-` project id, so it never touches production.
`firebase-tools@13` runs on Java 17 (newer CLIs need Java 21).
