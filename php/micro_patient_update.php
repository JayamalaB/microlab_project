<?php
// ─────────────────────────────────────────────────────────────────────────────
// SIMULATOR — Jayamala/ASMX "patient_update" (customer edits a patient)
// ─────────────────────────────────────────────────────────────────────────────
// Stands in for the real ASMX endpoint until Jayamala shares its URL, so the
// MicroLab server's customer-edit sync can be built and tested end to end.
// Same request wrapper and secure_id check as php/micro_booking.php.
//
// Request (POST, JSON):
//   { "mobile_no": "9888888888", "user_type": "customer",
//     "timestamp": "<unix seconds>", "secure_id": "<hmac>",
//     "action": "patient_update", "patient_id": "48213",
//     "patient_details": { "name", "mobile", "gender", "location", "address",
//       "email", "date_of_birth" (DD-MM-YY), "age", "relation",
//       "health_condition", "photo" } }
//
// Responses:
//   success: { "status": "success", "patient_id": "48213", "action": "patient_details_updated" }
//   failure: { "status": "failure", "patient_id": "48213"|null, "msg": "..." }
//
// Test switches (simulator only):
//   patient_id "0" or "notfound" → failure "Patient not found" (HTTP 404)
//   patient_id "error500"        → failure "Server error"      (HTTP 500), to test retry
//
// The secret comes ONLY from the CLIENT_SERVER_SECRET environment variable
// (the same value the MicroLab server signs with). Without it every request
// is refused — no secret is kept in this file.
// ─────────────────────────────────────────────────────────────────────────────

$CLIENT_SERVER_SECRET = getenv('CLIENT_SERVER_SECRET') ?: '';

$logDir   = __DIR__ . '/logs';
$logFile  = $logDir . '/patient_update.log';
$dataFile = $logDir . '/patients_updated.json';   // last details per patient_id, for checking
if (!file_exists($logDir)) mkdir($logDir, 0755, true);
// The logs hold patient names, mobiles and addresses, and this folder sits
// inside the public website: block all web access to it.
$denyFile = $logDir . '/.htaccess';
if (!file_exists($denyFile)) {
    file_put_contents($denyFile, "Require all denied\nDeny from all\n");
}

// ── Helpers ───────────────────────────────────────────────

function writeLog($lines) {
    global $logFile;
    $dateStr = date('d-m-Y H:i:s') . ' IST';
    $divider = str_repeat('-', 50);
    $entry   = "\n{$divider}\n[{$dateStr}]\n" . implode("\n", $lines) . "\n{$divider}\n";
    file_put_contents($logFile, $entry, FILE_APPEND);
}

// REQUEST part of the log block — the same layout as booking_sync.log.
// Filled once the body is read; every field received except secure_id.
$REQUEST_LINES = [];

function f($label, $value) {
    $v = ($value === null || $value === '') ? '-' : (is_scalar($value) ? (string)$value : json_encode($value));
    return '  ' . str_pad($label, 14) . ': ' . $v;
}

function requestLines($data) {
    $d = is_array($data['patient_details'] ?? null) ? $data['patient_details'] : [];
    return [
        'REQUEST',
        f('mobile_no',     $data['mobile_no']  ?? null),
        f('user_type',     $data['user_type']  ?? null),
        f('timestamp',     $data['timestamp']  ?? null),
        f('action',        $data['action']     ?? null),
        f('patient_id',    $data['patient_id'] ?? null),
        f('name',          $d['name']             ?? null),
        f('mobile',        $d['mobile']           ?? null),
        f('gender',        $d['gender']           ?? null),
        f('location',      $d['location']         ?? null),
        f('address',       $d['address']          ?? null),
        f('email',         $d['email']            ?? null),
        f('date_of_birth', $d['date_of_birth']    ?? null),
        f('age',           $d['age']              ?? null),
        f('relation',      $d['relation']         ?? null),
        f('health_cond',   $d['health_condition'] ?? null),
        f('photo',         $d['photo']            ?? null),
    ];
}

// $note: extra detail for the log only (e.g. why it was refused).
function reply($httpCode, $body, $note = null) {
    global $REQUEST_LINES;
    $resp = "RESPONSE  status:{$httpCode}";
    if (isset($body['action']))     $resp .= "  action={$body['action']}";
    if (isset($body['patient_id'])) $resp .= "  patient_id={$body['patient_id']}";
    if (isset($body['msg']))        $resp .= "  msg={$body['msg']}";
    $lines = $REQUEST_LINES ?: ['REQUEST  (no readable body)'];
    $lines[] = $resp;
    if ($note) $lines[] = "NOTE      {$note}";
    writeLog($lines);
    http_response_code($httpCode);
    echo json_encode($body);
    exit;
}

function fail($httpCode, $patientId, $msg, $note = null) {
    reply($httpCode, ['status' => 'failure', 'patient_id' => $patientId, 'msg' => $msg], $note);
}

function verifySecureId($mobile_no, $user_type, $timestamp, $receivedSecureId) {
    global $CLIENT_SERVER_SECRET;
    $message  = "{$mobile_no}|{$user_type}|{$timestamp}";
    $expected = hash_hmac('sha256', $message, $CLIENT_SERVER_SECRET);
    return hash_equals($expected, $receivedSecureId);
}

// ── Read request ──────────────────────────────────────────

header('Content-Type: application/json');

if ($_SERVER['REQUEST_METHOD'] !== 'POST') {
    fail(405, null, 'Use POST', 'method ' . $_SERVER['REQUEST_METHOD'] . ' refused');
}
if ($CLIENT_SERVER_SECRET === '') {
    fail(500, null, 'Simulator not configured', 'CLIENT_SERVER_SECRET is not set');
}

// JSON body, or ASMX style: the JSON in a form field (e.g. patientJson=…),
// like the booking methods' bookingJson.
$raw  = file_get_contents('php://input');
$data = json_decode($raw, true);
if (!is_array($data) && !empty($_POST)) {
    foreach ($_POST as $value) {
        $decoded = json_decode((string)$value, true);
        if (is_array($decoded)) { $data = $decoded; break; }
    }
}
if (!is_array($data)) {
    fail(400, null, 'Invalid JSON body', 'body is not JSON (' . strlen($raw) . ' bytes)');
}

$REQUEST_LINES = requestLines($data);

$mobile_no  = (string)($data['mobile_no'] ?? '');
$user_type  = (string)($data['user_type'] ?? '');
$timestamp  = (string)($data['timestamp'] ?? '');
$secure_id  = (string)($data['secure_id'] ?? '');
$action     = (string)($data['action']    ?? '');
$patient_id = isset($data['patient_id']) ? (string)$data['patient_id'] : null;
$details    = $data['patient_details'] ?? null;

// ── Wrapper + secure_id (same as booking sync) ────────────

if ($mobile_no === '' || $user_type === '' || $timestamp === '' || $secure_id === '') {
    fail(400, $patient_id, 'Missing required fields', 'missing mobile_no / user_type / timestamp / secure_id');
}

// ±5 minutes either way: machines' clocks differ by a few seconds, so a
// timestamp slightly "in the future" is normal, not an attack.
$ageSecs = time() - (int)$timestamp;
if (abs($ageSecs) > 300) {
    fail(401, $patient_id, "Request expired (age: {$ageSecs}s)", "timestamp off by {$ageSecs}s (allowed: 300)");
}

if (!verifySecureId($mobile_no, $user_type, $timestamp, $secure_id)) {
    // Debug aid: compare with the sender's fingerprint — never the secret
    // itself. fp = first 8 hex of sha256(secret); len = its length (an extra
    // space / quote shows up as a different length).
    $fp     = substr(hash('sha256', $CLIENT_SERVER_SECRET), 0, 8);
    $len    = strlen($CLIENT_SERVER_SECRET);
    $signed = "{$mobile_no}|{$user_type}|{$timestamp}";
    // Simulator only: the fingerprint (never the secret) is also returned so
    // the sender can compare straight away.
    reply(401,
        ['status' => 'failure', 'patient_id' => $patient_id, 'msg' => 'Invalid secure_id',
         'debug' => ['signed' => $signed, 'secret_fp' => $fp, 'secret_len' => $len]],
        "signature mismatch  signed=\"{$signed}\"  secret_fp={$fp} secret_len={$len}");
}

// ── Action + patient ──────────────────────────────────────

if ($action !== 'patient_update') {
    fail(400, $patient_id, "Unsupported action '{$action}'", null);
}
if ($patient_id === null || $patient_id === '') {
    fail(400, null, 'patient_id is required', null);
}
if ($patient_id === '0' || strtolower($patient_id) === 'notfound') {
    fail(404, $patient_id, 'Patient not found', 'test switch');
}
if (strtolower($patient_id) === 'error500') {
    fail(500, $patient_id, 'Server error', 'test switch');
}

// ── patient_details: all 11 fields, agreed formats ────────

if (!is_array($details)) {
    fail(400, $patient_id, 'patient_details is required', null);
}

$fields = ['name', 'mobile', 'gender', 'location', 'address', 'email',
           'date_of_birth', 'age', 'relation', 'health_condition', 'photo'];
$missing = array_values(array_filter($fields, fn($f) => !array_key_exists($f, $details)));
if ($missing) {
    fail(400, $patient_id, 'Missing patient_details fields: ' . implode(', ', $missing),
         null);
}

$errors = [];
if (trim((string)$details['name']) === '')                                   $errors[] = 'name is empty';
if (!preg_match('/^[6-9]\d{9}$/', (string)$details['mobile']))               $errors[] = 'mobile must be 10 digits';
if (!in_array((string)$details['gender'], ['male', 'female', 'other'], true)) $errors[] = 'gender must be male/female/other (lowercase)';
if (trim((string)$details['relation']) === '')                               $errors[] = 'relation is empty';
$dob = (string)($details['date_of_birth'] ?? '');
if ($dob !== '' && !preg_match('/^\d{2}-\d{2}-\d{2}$/', $dob))               $errors[] = 'date_of_birth must be DD-MM-YY';
$age = (string)($details['age'] ?? '');
if ($age !== '' && !preg_match('/^\d{1,3}$/', $age))                         $errors[] = 'age must be a number as text';
if ($dob === '' && $age === '')                                               $errors[] = 'date_of_birth or age is required';

if ($errors) {
    fail(400, $patient_id, 'Invalid patient_details: ' . implode('; ', $errors),
         null);
}

// ── "Update" the patient (simulator keeps the last details) ──

$store = file_exists($dataFile) ? (json_decode(file_get_contents($dataFile), true) ?: []) : [];
$store[$patient_id] = ['updated_at' => date('c'), 'by' => "{$user_type}:{$mobile_no}", 'patient_details' => $details];
file_put_contents($dataFile, json_encode($store, JSON_PRETTY_PRINT | JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES));

reply(200, ['status' => 'success', 'patient_id' => $patient_id, 'action' => 'patient_details_updated']);
