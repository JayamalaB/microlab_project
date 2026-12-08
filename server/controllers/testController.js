const crypto = require('crypto');
const https  = require('https');
const http   = require('http');
const db     = require('../config/db');
const { getSecret } = require('../services/secretCache');

// Maps ip_products row → shape TestModel.fromJson() expects
function mapProduct(r) {
  const original    = parseFloat(r.product_price ?? 0) || 0;
  const hasOffer    = r.offer === 'yes' || r.offer === '1' || r.offer == 1;
  const discountPct = hasOffer ? (parseFloat(r.discount_percent) || 0) : 0;
  const finalP      = hasOffer && discountPct > 0
    ? Math.round(original * (1 - discountPct / 100) * 100) / 100
    : original;

  return {
    id:             r.product_id?.toString(),
    name:           r.product_name   ?? '',
    type:           r.product_type   ?? 'single',
    category:       r.product_category ?? 'General',
    description:    r.product_description ?? '',
    original_price: original,
    final_price:    finalP,
    offer:          hasOffer ? 'yes' : 'no',
    offer_pct:      hasOffer ? discountPct : null,
    start_date:     r.offer_start_date ?? null,
    end_date:       r.offer_end_date   ?? null,
    doc_req:        (r.document_required === 'yes' || r.document_required == 1) ? 'yes' : 'no',
    pre_instrs:     r.pre_instructions ?? null,
    report_sts:     r.report_tat_hours != null ? `${Number(r.report_tat_hours)} hrs` : null,
    test_code:      r.test_code ?? null,
    package_type:   r.package_type ?? null,
    param_count:    r.param_count != null ? Number(r.param_count) : null,
    available_for_home: r.available_for_home ?? 1,
    available_for_lab:  r.available_for_lab  ?? 1,
    is_recommended:     r.is_recommended === 1 || r.is_recommended === '1' || r.is_recommended === true,
    recommended_ids:    r.recommended_ids ?? null,
  };
}

const DEFAULT_PAGE_SIZE = 20;
const MAX_PAGE_SIZE     = 100;

// LIKE wildcards in the customer's search text are matched literally.
function _likeEscape(s) {
  return String(s).replace(/[\\%_]/g, (c) => `\\${c}`);
}

// GET /api/tests — list active products from ip_products
//
// Optional filters: type, search (name / category / description), category,
// offer=yes (only products on offer), ids=1,2,3 (only these products, at most
// MAX_PAGE_SIZE — used to load the tests already on a booking).
//
// Paging: pass limit (1–100, default page size 20) and offset. The response
// then also carries total / hasMore so the app can load the next page.
// Without limit the full list is returned as before — checkout's family
// member sheet and My Bookings' edit-tests screen still rely on that.
exports.getCatalog = async (req, res) => {
  try {
    const { type, search, offer, packageCategoryId, audience } = req.query;
    const paged = req.query.limit !== undefined || req.query.offset !== undefined;

    let where    = 'WHERE product_active = 1 AND deleted_at IS NULL';
    const params = [];

    // mode is intentionally not filtered server-side — all tests are returned
    // and the client disables (but still shows) ones not available for the mode.

    if (type) {
      where += ' AND product_type = ?';
      params.push(type);
    }
    const term = typeof search === 'string' ? search.trim() : '';
    if (term) {
      const like = `%${_likeEscape(term)}%`;
      where += ' AND (product_name LIKE ? OR product_category LIKE ? OR product_description LIKE ? OR search_name LIKE ? OR search_keywords LIKE ?)';
      params.push(like, like, like, like, like);
    }
    if (packageCategoryId) {
      const catId = parseInt(packageCategoryId, 10);
      if (Number.isInteger(catId) && catId > 0) {
        where += ' AND FIND_IN_SET(?, package_category_ids) > 0';
        params.push(catId);
      }
    }
    if (audience && audience !== 'all') {
      where += ' AND FIND_IN_SET(?, product_audience) > 0';
      params.push(audience.toLowerCase());
    }
    if (offer === 'yes') {
      where += " AND offer IN ('yes', '1')";
    }
    if (req.query.ids !== undefined) {
      const ids = [...new Set(String(req.query.ids).split(','))]
        .map((s) => parseInt(s, 10))
        .filter((n) => Number.isInteger(n) && n > 0)
        .slice(0, MAX_PAGE_SIZE);
      if (ids.length === 0) return res.json({ success: true, data: [] });
      where += ` AND product_id IN (${ids.map(() => '?').join(',')})`;
      params.push(...ids);
    }

    if (!paged) {
      const [rows] = await db.execute(`SELECT * FROM ip_products ${where} ORDER BY product_name`, params);
      return res.json({ success: true, data: rows.map(mapProduct) });
    }

    const limitNum  = Math.min(Math.max(parseInt(req.query.limit, 10) || DEFAULT_PAGE_SIZE, 1), MAX_PAGE_SIZE);
    const offsetNum = Math.max(parseInt(req.query.offset, 10) || 0, 0);

    // LIMIT/OFFSET are validated integers, inlined because mysql2's execute()
    // rejects them as bound parameters on some MySQL/MariaDB versions.
    const [[rows], [[countRow]]] = await Promise.all([
      db.execute(
        `SELECT * FROM ip_products ${where} ORDER BY product_name, product_id LIMIT ${limitNum} OFFSET ${offsetNum}`,
        params
      ),
      db.execute(`SELECT COUNT(*) AS total FROM ip_products ${where}`, params),
    ]);
    const total = Number(countRow?.total) || 0;

    res.json({
      success: true,
      data:    rows.map(mapProduct),
      total,
      limit:   limitNum,
      offset:  offsetNum,
      hasMore: offsetNum + rows.length < total,
    });
  } catch (err) {
    const detail = `${err.message} | code=${err.code} | sql=${err.sql}`;
    console.error('getCatalog:', detail);
    res.status(500).json({ success: false, message: 'Server error', debug: detail });
  }
};

// GET /api/tests/categories — package categories from ip_package_categories,
// for the app's filter chips.
exports.getCategories = async (req, res) => {
  try {
    const [rows] = await db.execute(
      `SELECT category_id AS id, category_name AS name
       FROM ip_package_categories
       WHERE is_active = 1
       ORDER BY sort_order`
    );
    res.json({ success: true, data: rows });
  } catch (err) {
    console.error('getCategories:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// DEBUG: log first 5 /components calls to file + console, then go silent
const fs   = require('fs');
const path = require('path');
const _DBG_LOG = path.join(__dirname, '../logs/components-debug.log');
let _dbgCount = 0;
const _DBG_MAX = 5;
function _dbg(...args) {
  if (_dbgCount > _DBG_MAX) return;
  const line = `[${new Date().toISOString()}] ` + args.join(' ') + '\n';
  console.log('[components-debug]', ...args);
  try { fs.appendFileSync(_DBG_LOG, line); } catch (e) { console.error('log write failed:', e.message); }
}

// Calls ASMX GetGroupPackTestList, returns package_list array or [].
// Signing: HMAC-SHA256("<testCode>|<timestamp>", key from ip_key_rotations)
async function _callGroupPackList(testCode, testtype, timeoutMs = 8000) {
  const url = process.env.NEURALARC_GROUP_PACK_URL;
  _dbg(`_callGroupPackList  testCode=${testCode}  testtype=${testtype}  url=${url ?? 'NOT SET'}`);
  if (!url || !testCode) return [];
  try {
    const secret    = await getSecret();
    const timestamp = Math.floor(Date.now() / 1000);
    const secure_id = crypto.createHmac('sha256', secret).update(`${testCode}|${timestamp}`).digest('hex');
    const payload   = new URLSearchParams({
      timestamp: String(timestamp),
      secure_id,
      testid:    testCode,
      testtype,
    }).toString();
    _dbg(`  payload: ${payload}`);
    const parsed = new URL(url);
    const lib    = parsed.protocol === 'https:' ? https : http;
    return await new Promise((resolve) => {
      const req = lib.request({
        hostname: parsed.hostname,
        port:     parsed.port || (parsed.protocol === 'https:' ? 443 : 80),
        path:     parsed.pathname + parsed.search,
        method:   'POST',
        headers:  { 'Content-Type': 'application/x-www-form-urlencoded', 'Content-Length': Buffer.byteLength(payload) },
      }, (res) => {
        let data = '';
        res.on('data', c => (data += c));
        res.on('end', () => {
          _dbg(`  ASMX raw response (${res.statusCode}): ${data.slice(0, 300)}`);
          const match = data.match(/<string[^>]*>([\s\S]*?)<\/string>/);
          if (!match) {
            _dbg('  no <string> match in response — returning []');
            resolve([]); return;
          }
          try {
            const list = JSON.parse(match[1])?.package_list ?? [];
            _dbg(`  parsed package_list length: ${list.length}`);
            resolve(list);
          } catch (e) {
            _dbg(`  JSON parse error: ${e.message}`);
            resolve([]);
          }
        });
      });
      req.setTimeout(timeoutMs, () => { _dbg('  ASMX timeout'); req.destroy(); resolve([]); });
      req.on('error', (e) => { _dbg(`  ASMX request error: ${e.message}`); resolve([]); });
      req.write(payload);
      req.end();
    });
  } catch (e) { _dbg(`  _callGroupPackList exception: ${e.message}`); return []; }
}

// GET /api/tests/:id — single product
exports.getTest = async (req, res) => {
  try {
    const [rows] = await db.execute(
      'SELECT * FROM ip_products WHERE product_id = ? AND product_active = 1 AND deleted_at IS NULL',
      [req.params.id]
    );
    if (!rows.length)
      return res.status(404).json({ success: false, message: 'Product not found' });
    res.json({ success: true, package: mapProduct(rows[0]) });
  } catch (err) {
    console.error('getTest:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// GET /api/tests/:id/components — ASMX package expansion
// Returns the constituent tests for a Group or Pack product.
// Individual products return empty sections immediately (no ASMX call).
exports.getTestComponents = async (req, res) => {
  _dbgCount++;
  _dbg(`=== getTestComponents #${_dbgCount}  product_id=${req.params.id} ===`);
  try {
    const [rows] = await db.execute(
      'SELECT test_code, package_type FROM ip_products WHERE product_id = ? AND product_active = 1 AND deleted_at IS NULL',
      [req.params.id]
    );
    if (!rows.length) {
      _dbg('  product not found in DB');
      return res.status(404).json({ success: false, message: 'Product not found' });
    }

    const { test_code: testCode, package_type: rawType } = rows[0];
    _dbg(`  DB row → test_code=${testCode ?? 'NULL'}  package_type=${rawType ?? 'NULL'}`);
    const pkType = (rawType ?? 'Individual').trim();

    if (!testCode || pkType.toLowerCase() === 'individual') {
      _dbg(`  skipping ASMX — testCode=${testCode ?? 'NULL'}  pkType=${pkType}`);
      return res.json({ success: true, packageType: pkType, sections: [], flatItems: [], totalParams: 0 });
    }

    // Cache computed totalParams back to ip_products so the catalog list can show it
    const _cacheParamCount = (productId, count) => {
      if (count > 0)
        db.execute('UPDATE ip_products SET param_count = ? WHERE product_id = ?', [count, productId])
          .catch(e => console.error('[components] param_count cache failed:', e.message));
    };

    if (pkType.toLowerCase() === 'group') {
      const items  = await _callGroupPackList(testCode, 'Group');
      const mapped = items.map(i => ({ testCode: i.testid, testName: i.testname }));
      _cacheParamCount(req.params.id, mapped.length);
      return res.json({ success: true, packageType: pkType, sections: [], flatItems: mapped, totalParams: mapped.length });
    }

    // Pack — first call gets groups + individuals mixed
    const packItems  = await _callGroupPackList(testCode, 'Pack');
    const packGroups = packItems.filter(i => (i.TestType ?? '').toLowerCase() === 'group');
    const packFlat   = packItems.filter(i => (i.TestType ?? '').toLowerCase() !== 'group');

    // Expand each group in parallel
    const sections = await Promise.all(
      packGroups.map(async (g) => {
        const subItems = await _callGroupPackList(g.testid, 'Group');
        return {
          groupCode: g.testid,
          groupName: g.testname,
          items: subItems.map(i => ({ testCode: i.testid, testName: i.testname })),
        };
      })
    );

    const flatItems   = packFlat.map(i => ({ testCode: i.testid, testName: i.testname }));
    const totalParams = sections.reduce((s, g) => s + g.items.length, 0) + flatItems.length;
    _cacheParamCount(req.params.id, totalParams);

    return res.json({ success: true, packageType: pkType, sections, flatItems, totalParams });
  } catch (err) {
    console.error('getTestComponents:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};
