const db   = require('../config/db');
const fs   = require('fs');
const path = require('path');
const { fetchPatientData } = require('../utils/secureId');
const patientSync = require('../services/patientSync');

const LOG_FILE = path.join(__dirname, '..', 'logs', 'patients.log');
function writeLog(msg) {
  const ist = new Date().toLocaleString('en-IN', { timeZone: 'Asia/Kolkata', hour12: false }).replace(',', '') + ' IST';
  fs.appendFileSync(LOG_FILE, `[${ist}] ${msg}\n`, 'utf8');
}

function parseDob(str) {
  if (!str) return null;
  const parts = str.split('-');
  if (parts.length !== 3) return null;
  if (parts[0].length <= 2) return `${parts[2]}-${parts[1]}-${parts[0]}`;
  return str;
}

// Aliases ip_patients columns to the field names PatientModel.fromJson() expects
const PATIENT_SELECT = `
  patient_id, patient_id_ref,
  patient_name      AS name,
  patient_mobile    AS mobile,
  patient_gender    AS gender,
  patient_city      AS location,
  patient_address   AS address,
  patient_email     AS email,
  patient_dob       AS date_of_birth,
  patient_age       AS age,
  patient_relation  AS relation,
  health_conditions AS health_condition,
  patient_photo     AS photo
`;

exports.getPatients = async (req, res) => {
  try {
    const { user_id, client_id, mobile, user_type } = req.user;

    if (user_type === 'patient_user') {
      try {
        writeLog(`[getPatients] start sync for user_id=${user_id} mobile=${mobile}`);
        const patientRes = await fetchPatientData(mobile, 'customer');
        const rawPatients = (patientRes && Array.isArray(patientRes.patient))
          ? patientRes.patient : [];
        writeLog(`[getPatients] fetchPatientData returned ${rawPatients.length} patient(s)`);

        const selfP = rawPatients.find(p => p.relation === 'Self') || rawPatients[0];
        const createdBy = selfP?.name || mobile;

        for (const p of rawPatients) {
          const dob = parseDob(p.date_of_birth);
          writeLog(`[getPatients] processing patient_id_ref=${p.patient_id} name=${p.name}`);
          const [existing] = await db.query(
            'SELECT patient_id FROM ip_patients WHERE patient_id_ref = ? AND client_id = ?',
            [p.patient_id, client_id]
          );
          if (existing.length > 0) {
            await db.query(
              `UPDATE ip_patients
               SET patient_name=?, patient_gender=?, patient_city=?, patient_address=?,
                   patient_email=?, patient_dob=?, patient_age=?, patient_relation=?,
                   health_conditions=?, patient_photo=?, updated_by=?, updated_at=NOW()
               WHERE patient_id_ref=? AND client_id=?`,
              [(p.name || '').toUpperCase(), p.gender, p.location, p.address, p.email || null,
               dob, p.age || null, p.relation || null, p.health_condition || null, p.photo || null,
               createdBy, p.patient_id, client_id]
            );
          } else {
            await db.query(
              `INSERT INTO ip_patients
                 (patient_id_ref, client_id, patient_name, patient_mobile, patient_gender,
                  patient_city, patient_address, patient_email, patient_dob, patient_age,
                  patient_relation, health_conditions, patient_photo, created_by)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
              [p.patient_id, client_id, (p.name || '').toUpperCase(), mobile, p.gender, p.location, p.address,
               p.email || null, dob, p.age || null, p.relation || null,
               p.health_condition || null, p.photo || null, createdBy]
            );
          }
        }

        if (rawPatients.length > 0) {
          const selfP = rawPatients.find(p => p.relation === 'Self') || rawPatients[0];
          if (selfP && selfP.name) {
            await db.query(
              'UPDATE ip_users SET user_name=?, user_email=?, user_date_modified=NOW() WHERE user_id=?',
              [selfP.name, selfP.email || null, user_id]
            );
            await db.query(
              'UPDATE ip_clients SET client_name=?, client_date_modified=NOW() WHERE client_id=?',
              [selfP.name, client_id]
            );
            writeLog(`[getPatients] client_name updated to "${selfP.name}" for client_id=${client_id}`);
          }
        }
        writeLog(`[getPatients] sync complete`);
      } catch (syncErr) {
        writeLog(`[getPatients] SYNC ERROR: ${syncErr.message}`);
        console.error('getPatients sync error:', syncErr.message);
      }
    }

    const [rows] = await db.query(
      `SELECT ${PATIENT_SELECT}
       FROM ip_patients
       WHERE client_id = ? AND deleted_at IS NULL
       ORDER BY (patient_relation = 'Self') DESC, patient_id ASC`,
      [client_id]
    );
    res.json({ success: true, data: rows });
  } catch (err) {
    console.error('getPatients error:', err);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

exports.savePatient = async (req, res) => {
  try {
    const { user_id, client_id } = req.user;
    const {
      name, mobile, gender, location, address,
      email, date_of_birth, age, relation, health_condition, photo_url,
    } = req.body;

    if (!name || !mobile || !gender || !location || !address) {
      return res.status(422).json({ success: false, message: 'Required fields missing' });
    }

    const [[userRow]] = await db.query('SELECT user_name FROM ip_users WHERE user_id = ?', [user_id]);
    const createdBy = relation === 'Self' ? name : (userRow?.user_name || mobile);

    if (relation === 'Self') {
      await db.query(
        'UPDATE ip_users SET user_name=?, user_email=?, user_date_modified=NOW() WHERE user_id=?',
        [name, email || null, user_id]
      );
      await db.query(
        'UPDATE ip_clients SET client_name=?, client_date_modified=NOW() WHERE client_id=?',
        [name, client_id]
      );
    }

    const [result] = await db.query(
      `INSERT INTO ip_patients
         (client_id, patient_name, patient_mobile, patient_gender, patient_city,
          patient_address, patient_email, patient_dob, patient_age, patient_relation,
          health_conditions, patient_photo, created_by)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      [client_id, name.toUpperCase(), mobile, gender, location, address,
       email || null, date_of_birth || null, age || null,
       relation || null, health_condition || null, photo_url || null, createdBy]
    );

    const [rows] = await db.query(
      `SELECT ${PATIENT_SELECT} FROM ip_patients WHERE patient_id = ?`,
      [result.insertId]
    );
    res.json({ success: true, data: rows[0] });
  } catch (err) {
    console.error('savePatient error:', err);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

exports.updatePatient = async (req, res) => {
  try {
    const { user_id, client_id, mobile: jwtMobile } = req.user;
    const { id } = req.params;
    const {
      name, gender, location, address,
      email, date_of_birth, age, health_condition, photo_url,
    } = req.body;
    let { mobile, relation } = req.body;

    if (!name || !mobile || !gender || !location || !address) {
      return res.status(422).json({ success: false, message: 'Required fields missing' });
    }

    // The account's own (Self) profile keeps its mobile — the login number —
    // and stays "Self", whatever the app sends.
    const [[current]] = await db.query(
      `SELECT patient_id, patient_id_ref, patient_mobile, patient_relation FROM ip_patients
       WHERE (patient_id=? OR patient_id_ref=?) AND (client_id=? OR patient_mobile=?) LIMIT 1`,
      [id, id, client_id, jwtMobile]
    );
    const isSelf = String(current?.patient_relation ?? '').toLowerCase() === 'self';
    if (isSelf) {
      if (mobile !== current.patient_mobile || relation !== 'Self') {
        writeLog(`[updatePatient] Self profile patient_id=${current.patient_id} — mobile/relation kept (sent mobile=${mobile} relation=${relation})`);
      }
      mobile   = current.patient_mobile;
      relation = 'Self';
    }

    // Already in ASMX → send the new details there FIRST; save nothing unless
    // ASMX answers "success" (services/patientSync.js).
    if (current?.patient_id_ref) {
      const asmx = await patientSync.sendBeforeSave({
        patient_id: current.patient_id, patient_id_ref: current.patient_id_ref,
        patient_name: name, patient_mobile: mobile, patient_gender: gender,
        patient_city: location, patient_address: address, patient_email: email,
        patient_dob: date_of_birth, patient_age: age, patient_relation: relation,
        health_conditions: health_condition, patient_photo: photo_url,
      }, jwtMobile);
      if (!asmx.ok) {
        writeLog(`[updatePatient] patient_id=${current.patient_id} NOT saved — ASMX ${asmx.kind}: ${asmx.message}`);
        return res.status(asmx.kind === 'refused' ? 422 : 502).json({
          success: false,
          message: asmx.kind === 'refused'
            ? `Could not update: ${asmx.message}`
            : 'Could not update the details right now. Please try again.',
          asmxSync: 'failed',
        });
      }
    }

    const [[userRow]] = await db.query('SELECT user_name FROM ip_users WHERE user_id = ?', [user_id]);
    const updatedBy = relation === 'Self' ? name : (userRow?.user_name || mobile);

    if (relation === 'Self') {
      await db.query(
        'UPDATE ip_users SET user_name=?, user_email=?, user_date_modified=NOW() WHERE user_id=?',
        [name, email || null, user_id]
      );
      await db.query(
        'UPDATE ip_clients SET client_name=?, client_date_modified=NOW() WHERE client_id=?',
        [name, client_id]
      );
    }

    const SET_CLAUSE = `
       SET patient_name=?, patient_mobile=?, patient_gender=?, patient_city=?, patient_address=?,
           patient_email=?, patient_dob=?, patient_age=?, patient_relation=?,
           health_conditions=?, patient_photo=?, updated_by=?,
           created_by=COALESCE(NULLIF(created_by,''), ?), updated_at=NOW()`;

    const fields = [name.toUpperCase(), mobile, gender, location, address,
      email || null, date_of_birth || null, age || null,
      relation || null, health_condition || null, photo_url || null, updatedBy, updatedBy];

    // Try matching by patient_id + client_id first, then fall back to patient_mobile
    // (covers users whose client_id was set by admin or differs from JWT client_id)
    let [result] = await db.query(
      `UPDATE ip_patients ${SET_CLAUSE}
       WHERE patient_id=? AND (client_id=? OR patient_mobile=?)`,
      [...fields, id, client_id, jwtMobile]
    );

    if (result.affectedRows === 0) {
      [result] = await db.query(
        `UPDATE ip_patients ${SET_CLAUSE}
         WHERE patient_id_ref=? AND (client_id=? OR patient_mobile=?)`,
        [...fields, id, client_id, jwtMobile]
      );
    }

    if (result.affectedRows === 0) {
      return res.status(404).json({ success: false, message: 'Patient not found' });
    }

    const [rows] = await db.query(
      `SELECT ${PATIENT_SELECT} FROM ip_patients
       WHERE (patient_id=? OR patient_id_ref=?) AND (client_id=? OR patient_mobile=?) LIMIT 1`,
      [id, id, client_id, jwtMobile]
    );
    const saved = rows[0];

    // ASMX already accepted it above; a patient not in ASMX yet is saved
    // locally only and goes with its first booking.
    let asmxSync = 'local';
    if (saved?.patient_id) {
      asmxSync = saved.patient_id_ref ? 'synced' : 'local';
      await patientSync.markEdited(saved.patient_id, 'customer');
    }
    writeLog(`[updatePatient] patient_id=${saved?.patient_id} saved by customer — asmx=${asmxSync}`);
    res.json({ success: true, data: saved, asmxSync });
  } catch (err) {
    console.error('updatePatient error:', err);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

exports.deletePatient = async (req, res) => {
  try {
    const { client_id } = req.user;
    const { id } = req.params;

    const [result] = await db.query(
      `UPDATE ip_patients SET deleted_at = NOW()
       WHERE patient_id = ? AND client_id = ? AND deleted_at IS NULL`,
      [id, client_id]
    );

    if (result.affectedRows === 0) {
      return res.status(404).json({ success: false, message: 'Patient not found' });
    }

    res.json({ success: true, message: 'Patient removed' });
  } catch (err) {
    console.error('deletePatient error:', err);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};
