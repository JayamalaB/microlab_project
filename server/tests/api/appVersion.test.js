// GET /api/app/version — the app's update check (routes/appVersion.js).
const request = require('supertest');
const { buildTestApp } = require('../helpers/testApp');

const app = buildTestApp('/api/app', require('../../routes/appVersion'));
const KEYS = ['APP_ANDROID_MIN_BUILD', 'APP_ANDROID_LATEST_BUILD', 'APP_ANDROID_STORE_URL',
  'APP_IOS_MIN_BUILD', 'APP_IOS_LATEST_BUILD', 'APP_IOS_STORE_URL', 'APP_UPDATE_MESSAGE'];
const saved = {};
beforeEach(() => KEYS.forEach((k) => { saved[k] = process.env[k]; delete process.env[k]; }));
afterEach(() => KEYS.forEach((k) => { if (saved[k] === undefined) delete process.env[k]; else process.env[k] = saved[k]; }));

test('public, no login; nothing set → 0 (never asks to update), Play Store link by default', async () => {
  const res = await request(app).get('/api/app/version');
  expect(res.status).toBe(200);
  expect(res.body.data).toEqual({
    android: { min_build: 0, latest_build: 0, store_url: 'https://play.google.com/store/apps/details?id=com.neuralarc.microlab' },
    ios:     { min_build: 0, latest_build: 0, store_url: null },
    message: null,
  });
  expect(res.headers['cache-control']).toBe('no-store');
});

test('reads the numbers and message from .env', async () => {
  Object.assign(process.env, {
    APP_ANDROID_MIN_BUILD: '9', APP_ANDROID_LATEST_BUILD: '11',
    APP_IOS_MIN_BUILD: '3', APP_IOS_LATEST_BUILD: '4', APP_IOS_STORE_URL: 'https://apps.apple.com/app/id123',
    APP_UPDATE_MESSAGE: ' Please update. ',
  });
  const { body } = await request(app).get('/api/app/version');
  expect(body.data.android).toMatchObject({ min_build: 9, latest_build: 11 });
  expect(body.data.ios).toEqual({ min_build: 3, latest_build: 4, store_url: 'https://apps.apple.com/app/id123' });
  expect(body.data.message).toBe('Please update.');
});

test('latest is never below min; junk values → 0', async () => {
  Object.assign(process.env, { APP_ANDROID_MIN_BUILD: '12', APP_ANDROID_LATEST_BUILD: '10', APP_IOS_MIN_BUILD: 'abc' });
  const { body } = await request(app).get('/api/app/version');
  expect(body.data.android).toMatchObject({ min_build: 12, latest_build: 12 });
  expect(body.data.ios.min_build).toBe(0);
});
