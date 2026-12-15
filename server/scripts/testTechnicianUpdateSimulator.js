'use strict';
// Checks the technician_update SIMULATOR (php/micro_technician_update.php):
// one signed request per case, compared with the expected reply.
//
//   PowerShell:  $env:CLIENT_SERVER_SECRET = '<the simulator's secret>'
//                node scripts/testTechnicianUpdateSimulator.js [url]
//
// Simulator only: refuses any other URL, so test data never reaches real ASMX.
const { createHmac } = require('crypto');

const url    = process.argv[2] || 'https://jayamala.neuralarc.com/micro_technician_update.php';
const secret = process.env.CLIENT_SERVER_SECRET;
if (!/\/micro_technician_update\.php$/.test(url)) {
  console.error('Only the simulator (…/micro_technician_update.php) can be tested with this script.');
  process.exit(2);
}
if (!secret) {
  console.error('Set CLIENT_SERVER_SECRET to the same value the simulator uses.');
  process.exit(2);
}

const DETAILS = { name: 'Test Technician', email: 'test@example.com', tech_photo: 'https://example.com/photo.jpg' };

function payload({ ageSecs = 0, badSignature = false, ...changes } = {}) {
  const p = {
    mobile_no: '9888888888', user_type: 'technician',
    timestamp: String(Math.floor(Date.now() / 1000) - ageSecs),
    action: 'technician_update', technician_id: 'TEST1', technician_details: DETAILS, ...changes,
  };
  p.secure_id = badSignature ? '0'.repeat(64)
    : createHmac('sha256', secret).update(`${p.mobile_no}|${p.user_type}|${p.timestamp}`).digest('hex');
  return p;
}

// [case, request, expected HTTP status, expected action / msg]
const CASES = [
  ['valid update',            payload(),                                                           200, /^technician_details_updated$/],
  ['email and photo cleared', payload({ technician_details: { ...DETAILS, email: '', tech_photo: '' } }), 200, /^technician_details_updated$/],
  ['wrong signature',         payload({ badSignature: true }),                                     401, /Invalid secure_id/],
  ['old timestamp',           payload({ ageSecs: 600 }),                                           401, /expired/],
  ['wrong action',            payload({ action: 'patient_update' }),                               400, /Unsupported action/],
  ['no technician_id',        payload({ technician_id: '' }),                                      400, /technician_id is required/],
  ['tech_photo missing',      payload({ technician_details: { name: 'A B', email: '' } }),          400, /Missing technician_details fields: tech_photo/],
  ['empty name',              payload({ technician_details: { ...DETAILS, name: '' } }),           400, /name is empty/],
  ['technician not found',    payload({ technician_id: 'notfound' }),                              404, /Technician not found/],
  ['server error',            payload({ technician_id: 'error500' }),                              500, /Server error/],
];

(async () => {
  let failed = 0;
  for (const [name, body, status, expected] of CASES) {
    let got;
    try {
      const res  = await fetch(url, { method: 'POST', body: new URLSearchParams({ technicianJson: JSON.stringify(body) }) });
      const raw  = await res.text();
      const xml  = /<string[^>]*>([\s\S]*)<\/string>/.exec(raw);
      let reply  = {};
      try {
        reply = JSON.parse((xml ? xml[1] : raw).replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&'));
      } catch { /* shown below */ }
      got = { ok: Boolean(xml) && res.status === status && expected.test(reply.action ?? reply.msg ?? ''), text: `HTTP ${res.status} ${raw.slice(0, 250)}` };
    } catch (e) {
      got = { ok: false, text: e.cause?.message ?? e.message };
    }
    if (!got.ok) failed++;
    console.log(`${got.ok ? 'PASS' : 'FAIL'}  ${name}${got.ok ? '' : `\n      expected HTTP ${status} ${expected}\n      got      ${got.text}`}`);
  }
  console.log(`\n${CASES.length - failed} of ${CASES.length} passed`);
  process.exitCode = failed ? 1 : 0;
})();
