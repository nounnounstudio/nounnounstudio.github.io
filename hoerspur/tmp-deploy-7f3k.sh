#!/bin/bash
set -e
mkdir -p ~/hoerspur-server/functions && cd ~/hoerspur-server
cat > firebase.json <<'HOERSPUR_EOF'
{
  "firestore": { "rules": "firestore.rules", "indexes": "firestore.indexes.json" },
  "functions": [{ "source": "functions", "runtime": "nodejs22", "codebase": "default" }]
}
HOERSPUR_EOF
cat > .firebaserc <<'HOERSPUR_EOF'
{ "projects": { "default": "hoerspur-b249f" } }
HOERSPUR_EOF
cat > firestore.rules <<'HOERSPUR_EOF'
rules_version = '2';
service cloud.firestore {
  match /databases/{database}/documents {
    // Anonyme Hör-Statistik: jedes Gerät schreibt nur seinen eigenen Eintrag, niemand liest direkt.
    match /stats/{showId}/users/{uid} {
      allow create, update: if request.auth != null && request.auth.uid == uid
        && request.resource.data.keys().hasOnly(['follow', 'heard', 'ratingSum', 'ratingN', 'at'])
        && request.resource.data.follow is bool
        && request.resource.data.heard is int && request.resource.data.heard >= 0 && request.resource.data.heard < 100000
        && request.resource.data.ratingN is int && request.resource.data.ratingN >= 0 && request.resource.data.ratingN < 100000
        && request.resource.data.ratingSum is int
        && request.resource.data.ratingSum >= request.resource.data.ratingN
        && request.resource.data.ratingSum <= request.resource.data.ratingN * 5;
      allow read, delete: if false;
    }
    // Gebuchte Spotlights: für alle lesbar, schreiben nur der Server.
    match /spotlights/{id} {
      allow read: if true;
      allow write: if false;
    }
    // Beanspruchte Shows: nur der eigene Podcaster sieht sie.
    match /claims/{showId} {
      allow read: if request.auth != null && resource.data.uid == request.auth.uid;
      allow write: if false;
    }
    // Kaufbelege: nur Server.
    match /purchases/{id} {
      allow read, write: if false;
    }
  }
}
HOERSPUR_EOF
cat > firestore.indexes.json <<'HOERSPUR_EOF'
{
  "indexes": [
    {
      "collectionGroup": "spotlights",
      "queryScope": "COLLECTION",
      "fields": [
        { "fieldPath": "showId", "order": "ASCENDING" },
        { "fieldPath": "until", "order": "ASCENDING" }
      ]
    }
  ],
  "fieldOverrides": []
}
HOERSPUR_EOF
cat > functions/package.json <<'HOERSPUR_EOF'
{
  "name": "hoerspur-functions",
  "private": true,
  "main": "index.js",
  "engines": { "node": "22" },
  "dependencies": {
    "firebase-admin": "^13.0.0",
    "firebase-functions": "^6.1.0"
  }
}
HOERSPUR_EOF
cat > functions/index.js <<'HOERSPUR_EOF'
// Hörspur-Server: Show beanspruchen, Podcaster-Zahlen, Spotlight buchen & zählen.
const { onCall, HttpsError } = require('firebase-functions/v2/https');
const { setGlobalOptions } = require('firebase-functions/v2');
const admin = require('firebase-admin');
const { FieldValue, AggregateField, Timestamp } = require('firebase-admin/firestore');

admin.initializeApp();
setGlobalOptions({ region: 'europe-west3', maxInstances: 5, memory: '256MiB' });
const db = admin.firestore();

const SPOT_DAYS = { hoerspur_spotlight_7: 7, hoerspur_spotlight_14: 14, hoerspur_spotlight_28: 28 };
const str = (v, max = 300) => (typeof v === 'string' ? v.slice(0, max) : '');

function needVerified(req) {
  const t = req.auth && req.auth.token;
  if (!t || !t.email || !t.email_verified) throw new HttpsError('failed-precondition', 'verify');
  return { uid: req.auth.uid, email: String(t.email).toLowerCase() };
}

async function ownClaim(uid, showId) {
  if (!showId) throw new HttpsError('invalid-argument', 'showId');
  const snap = await db.collection('claims').doc(showId).get();
  if (!snap.exists || snap.data().uid !== uid) throw new HttpsError('permission-denied', 'not-owner');
  return snap.data();
}

// Show beanspruchen: Die Feed-Adresse kommt von Apple (nicht vom Gerät), die E-Mail muss im Feed stehen.
exports.claimShow = onCall(async (req) => {
  const { uid, email } = needVerified(req);
  const showId = str(req.data && req.data.showId, 40).replace(/[^0-9A-Za-z_-]/g, '');
  if (!showId) throw new HttpsError('invalid-argument', 'showId');

  const ref = db.collection('claims').doc(showId);
  const existing = await ref.get();
  if (existing.exists && existing.data().uid !== uid) throw new HttpsError('permission-denied', 'taken');

  let info;
  try {
    const r = await fetch(`https://itunes.apple.com/lookup?id=${encodeURIComponent(showId)}&entity=podcast`, { signal: AbortSignal.timeout(15000) });
    info = ((await r.json()).results || [])[0];
  } catch (e) {
    throw new HttpsError('unavailable', 'lookup');
  }
  if (!info || !info.feedUrl) throw new HttpsError('not-found', 'show');

  let xml = '';
  try {
    const r = await fetch(info.feedUrl, { headers: { 'User-Agent': 'Hoerspur/1.1 (+https://nounnounstudio.github.io/hoerspur/)' }, redirect: 'follow', signal: AbortSignal.timeout(20000) });
    xml = (await r.text()).slice(0, 5000000).toLowerCase();
  } catch (e) {
    throw new HttpsError('unavailable', 'feed');
  }
  if (!xml.includes(email)) throw new HttpsError('permission-denied', 'no-match');

  await ref.set({
    uid,
    email,
    title: str(info.collectionName || req.data.title, 200),
    author: str(info.artistName || req.data.author, 200),
    artwork: str(info.artworkUrl600 || info.artworkUrl100 || req.data.artwork, 500),
    genre: str(info.primaryGenreName || req.data.genre, 80),
    feedUrl: str(info.feedUrl, 500),
    at: FieldValue.serverTimestamp(),
  });
  return { ok: true };
});

// Zahlen für das Podcaster-Dashboard (nur für den Besitzer der Show).
exports.showStats = onCall(async (req) => {
  const { uid } = needVerified(req);
  const showId = str(req.data && req.data.showId, 40);
  await ownClaim(uid, showId);
  const users = db.collection('stats').doc(showId).collection('users');
  const [trackers, listeners, agg, spots] = await Promise.all([
    users.where('follow', '==', true).count().get(),
    users.where('heard', '>', 0).count().get(),
    users.aggregate({ heard: AggregateField.sum('heard'), rs: AggregateField.sum('ratingSum'), rn: AggregateField.sum('ratingN') }).get(),
    db.collection('spotlights').where('showId', '==', showId).get(),
  ]);
  const a = agg.data();
  const rn = a.rn || 0;
  return {
    trackers: trackers.data().count,
    listeners: listeners.data().count,
    heard: a.heard || 0,
    ratings: rn,
    rating: rn ? (a.rs || 0) / rn : 0,
    spotlights: spots.docs
      .map((d) => {
        const s = d.data();
        return { until: s.until.toMillis(), impressions: s.impressions || 0, clicks: s.clicks || 0, subscribes: s.subscribes || 0 };
      })
      .sort((x, y) => y.until - x.until),
  };
});

// Nach dem Kauf im Store: Spotlight freischalten (verlängert einen laufenden Spotlight).
exports.bookSpotlight = onCall(async (req) => {
  const { uid } = needVerified(req);
  const d = req.data || {};
  const showId = str(d.showId, 40);
  const claim = await ownClaim(uid, showId);
  const days = SPOT_DAYS[d.productId];
  if (!days) throw new HttpsError('invalid-argument', 'product');
  const platform = d.platform === 'ios' ? 'ios' : 'android';
  const purchaseId = str(d.purchaseId, 200);
  if (!purchaseId) throw new HttpsError('invalid-argument', 'purchase');
  const pid = `${platform}_${purchaseId}`.replace(/[^0-9A-Za-z_.-]/g, '_').slice(0, 300);

  const purchaseRef = db.collection('purchases').doc(pid);
  return db.runTransaction(async (tx) => {
    const done = await tx.get(purchaseRef);
    if (done.exists) return { ok: true, already: true };
    const running = await tx.get(db.collection('spotlights').where('showId', '==', showId).where('until', '>', Timestamp.now()));
    let start = Date.now();
    running.docs.forEach((s) => (start = Math.max(start, s.data().until.toMillis())));
    const until = Timestamp.fromMillis(start + days * 86400000);
    const spotRef = db.collection('spotlights').doc();
    tx.set(spotRef, {
      showId,
      title: claim.title || '',
      author: claim.author || '',
      artwork: claim.artwork || '',
      genre: claim.genre || '',
      feedUrl: claim.feedUrl || '',
      pitch: str(d.pitch, 90),
      until,
      impressions: 0,
      clicks: 0,
      subscribes: 0,
      createdAt: FieldValue.serverTimestamp(),
    });
    tx.set(purchaseRef, {
      uid,
      showId,
      spotId: spotRef.id,
      productId: d.productId,
      platform,
      purchaseId,
      verification: str(d.verification, 20000),
      at: FieldValue.serverTimestamp(),
    });
    return { ok: true, until: until.toMillis() };
  });
});

// Einblendung / Aufruf / Abo eines Spotlights zählen.
exports.spotEvent = onCall(async (req) => {
  if (!req.auth) throw new HttpsError('unauthenticated', 'auth');
  const id = str(req.data && req.data.id, 60).replace(/[^0-9A-Za-z]/g, '');
  const field = { impression: 'impressions', click: 'clicks', subscribe: 'subscribes' }[req.data && req.data.type];
  if (!id || !field) throw new HttpsError('invalid-argument', 'event');
  try {
    await db.collection('spotlights').doc(id).update({ [field]: FieldValue.increment(1) });
  } catch (e) {
    // Spotlight existiert nicht mehr – ignorieren.
  }
  return { ok: true };
});
HOERSPUR_EOF
cd functions && npm install --silent && cd ..
npx --yes firebase-tools@latest deploy --project hoerspur-b249f --only firestore,functions --non-interactive --force
echo "=== HOERSPUR DEPLOY FERTIG ==="
