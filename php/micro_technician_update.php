<?php
// ─────────────────────────────────────────────────────────────────────────────
// SIMULATOR — Jayamala/ASMX "technician_update" (technician edits own profile)
// ─────────────────────────────────────────────────────────────────────────────
// Stands in for the real ASMX method until Jayamala shares its URL.
// Same wrapper and secure_id check as php/micro_patient_update.php.
//
// Request (POST): form field technicianJson=<json> (what our server sends),
// or the same JSON as the raw body:
//   { "mobile_no": "9888888888", "user_type": "technician",
//     "timestamp": "<unix seconds>", "secure_id": "<hmac>",
//     "action": "technician_update", "technician_id": "262",
//     "technician_details": { "name", "email", "tech_photo" } }
//   email / tech_photo may be "" (cleared / photo removed).
//
// Responses (form request → ASMX style <string>{json}</string>, JSON body → JSON):
//   success: { "status": "success", "technician_id": "262", "action": "technician_details_updated" }
//   failure: { "status": "failure", "technician_id": "262"|null, "msg": "..." }
//
// Test switches (simulator only), by technician_id:
//   "0" or "notfound" → failure "Technician not found" (HTTP 404)
//   "error500"        → failure "Server error"         (HTTP 500)
//   "slow"            → answers after 10 s, longer than our server waits
//
// The secret comes ONLY from the CLIENT_SERVER_SECRET environment variable
// (the same value the MicroLab server signs with). Without it every request
// is refused — no secret is kept in this file.
// ─────────────────────────────────────────────────────────────────────────────

ini_set('display_errors', '0');
date_default_timezone_set('Asia/Kolkata');

$CLIENT_SERVER_SECRET = getenv('CLIENT_SERVER_SECRET') ?: '';

$logDir   = __DIR__ . '/logs';
$logFile  = $logDir . '/technician_update.log';
$dataFile = $logDir . '/technicians_updated.json';   // last details per technician_id, for checking
if (!file_exists($logDir)) mkdir($logDir, 0755, true);
// The logs hold names, mobiles and emails, and this folder sits inside the
// public website: block all web access to it.
$denyFile = $logDir . '/.htaccess';
if (!file_exists($denyFile)) {
    file_put_contents($denyFile, "Require all denied\nDeny from all\n");
}

// ── Helpers ───────────────────────────────────────────────

$REQUEST_LINES = [];      // filled once the body is read; never holds secure_id
$AS_XML        = false;   // true when the JSON came in a form field

function writeLog($lines) {
    global $logFile;
    $dateStr = date('d-m-Y H:i:s') . ' IST';
    $divider = str_repeat('-', 50);
    $entry   = "\n{$divider}\n[{$dateStr}]\n" . implode("\n", $lines) . "\n{$divider}\n";
    file_put_contents($logFile, $entry, FILE_APPEND);
}

// Any JSON value as text ('' for null / objects / lists).
function text($v) {
    return is_scalar($v) ? (string)$v : '';
}

function f($label, $value) {
    $v = text($value);
    return '  ' . str_pad($label, 14) . ': ' . ($v === '' ? '-' : $v);
}

function requestLines($data) {
    $d = is_array($data['technician_details'] ?? null) ? $data['technician_details'] : [];
    return [
        'REQUEST',
        f('mobile_no',     $data['mobile_no']     ?? null),
        f('user_type',     $data['user_type']     ?? null),
        f('timestamp',     $data['timestamp']     ?? null),
        f('action',        $data['action']        ?? null),
        f('technician_id', $data['technician_id'] ?? null),
        f('name',          $d['name']             ?? null),
        f('email',         $d['email']            ?? null),
        f('tech_photo',    $d['tech_photo']       ?? null),
    ];
}

// $note: extra detail for the log only (e.g. why it was refused).
function reply($httpCode, $body, $note = null) {
    global $REQUEST_LINES, $AS_XML;
    $resp = "RESPONSE  status:{$httpCode}";
    if (isset($body['action']))        $resp .= "  action={$body['action']}";
    if (isset($body['technician_id'])) $resp .= "  technician_id={$body['technician_id']}";
    if (isset($body['msg']))           $resp .= "  msg={$body['msg']}";
    $lines = $REQUEST_LINES ?: ['REQUEST  (no readable body)'];
    $lines[] = $resp;
    if ($note) $lines[] = "NOTE      {$note}";
    writeLog($lines);

    http_response_code($httpCode);
    $json = json_encode($body, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
    if ($AS_XML) {
        header('Content-Type: text/xml; charset=utf-8');
        echo '<?xml version="1.0" encoding="utf-8"?>' . "\n"
           . '<string xmlns="http://tempuri.org/">' . htmlspecialchars($json, ENT_NOQUOTES, 'UTF-8') . '</string>';
    } else {
        header('Content-Type: application/json');
        echo $json;
    }
    exit;
}

function fail($httpCode, $technicianId, $msg, $note = null) {
    reply($httpCode, ['status' => 'failure', 'technician_id' => $technicianId, 'msg' => $msg], $note);
}

// ── Read request ──────────────────────────────────────────

if ($_SERVER['REQUEST_METHOD'] !== 'POST') {
    fail(405, null, 'Use POST', 'method ' . $_SERVER['REQUEST_METHOD'] . ' refused');
}
if ($CLIENT_SERVER_SECRET === '') {
    fail(500, null, 'Simulator not configured', 'CLIENT_SERVER_SECRET is not set');
}

if (isset($_POST['technicianJson'])) {
    $AS_XML = true;
    $raw    = (string)$_POST['technicianJson'];
} else {
    $raw = file_get_contents('php://input');
}
$data = json_decode($raw, true);
if (!is_array($data)) {
    fail(400, null, 'Invalid JSON body', 'no technicianJson field and the body is not JSON (' . strlen($raw) . ' bytes)');
}

$REQUEST_LINES = requestLines($data);

$mobile_no     = text($data['mobile_no'] ?? '');
$user_type     = text($data['user_type'] ?? '');
$timestamp     = text($data['timestamp'] ?? '');
$secure_id     = text($data['secure_id'] ?? '');
$action        = text($data['action']    ?? '');
$technician_id = text($data['technician_id'] ?? '');
$technician_id = $technician_id === '' ? null : $technician_id;
$details       = $data['technician_details'] ?? null;

// ── Wrapper + secure_id ───────────────────────────────────

if ($mobile_no === '' || $user_type === '' || $timestamp === '' || $secure_id === '') {
    fail(400, $technician_id, 'Missing required fields', 'missing mobile_no / user_type / timestamp / secure_id');
}

// ±5 minutes either way: the two machines' clocks may differ slightly.
$ageSecs = time() - (int)$timestamp;
if (abs($ageSecs) > 300) {
    fail(401, $technician_id, "Request expired (age: {$ageSecs}s)", "timestamp off by {$ageSecs}s (allowed: 300)");
}

$signed = "{$mobile_no}|{$user_type}|{$timestamp}";
if (!hash_equals(hash_hmac('sha256', $signed, $CLIENT_SERVER_SECRET), $secure_id)) {
    // Compare secret_fp / secret_len with the sender's to spot a different or
    // badly copied secret. Log only; the secret itself is never written.
    $fp  = substr(hash('sha256', $CLIENT_SERVER_SECRET), 0, 8);
    $len = strlen($CLIENT_SERVER_SECRET);
    fail(401, $technician_id, 'Invalid secure_id', "signature mismatch  signed=\"{$signed}\"  secret_fp={$fp} secret_len={$len}");
}

// ── Action + technician ───────────────────────────────────

if ($user_type !== 'technician') {
    fail(400, $technician_id, "user_type must be 'technician'");
}
if ($action !== 'technician_update') {
    fail(400, $technician_id, "Unsupported action '{$action}'");
}
if ($technician_id === null) {
    fail(400, null, 'technician_id is required');
}
switch (strtolower($technician_id)) {
    case '0':
    case 'notfound': fail(404, $technician_id, 'Technician not found', 'test switch');
    case 'error500': fail(500, $technician_id, 'Server error', 'test switch');
    case 'slow':     sleep(10); break;
}

// ── technician_details: all 3 fields ──────────────────────

if (!is_array($details)) {
    fail(400, $technician_id, 'technician_details is required');
}
$missing = array_values(array_filter(['name', 'email', 'tech_photo'], fn($k) => !array_key_exists($k, $details)));
if ($missing) {
    fail(400, $technician_id, 'Missing technician_details fields: ' . implode(', ', $missing));
}

$email  = text($details['email']);
$photo  = text($details['tech_photo']);
$errors = [];
if (trim(text($details['name'])) === '')                            $errors[] = 'name is empty';
if ($email !== '' && !filter_var($email, FILTER_VALIDATE_EMAIL))    $errors[] = 'email is not valid';
if ($photo !== '' && !preg_match('#^https?://\S+$#i', $photo))      $errors[] = 'tech_photo must be a full URL';
if ($errors) {
    fail(400, $technician_id, 'Invalid technician_details: ' . implode('; ', $errors));
}

// ── "Update" the technician (simulator keeps the last details) ──

$store = file_exists($dataFile) ? (json_decode(file_get_contents($dataFile), true) ?: []) : [];
$store[$technician_id] = ['updated_at' => date('c'), 'by' => "{$user_type}:{$mobile_no}", 'technician_details' => $details];
file_put_contents($dataFile, json_encode($store, JSON_PRETTY_PRINT | JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES), LOCK_EX);

reply(200, ['status' => 'success', 'technician_id' => $technician_id, 'action' => 'technician_details_updated']);
