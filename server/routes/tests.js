const express = require('express');
const router = express.Router();
const testController = require('../controllers/testController');

// GET /api/tests — catalog (full list, or one page with ?limit=&offset=)
router.get('/', testController.getCatalog);

// GET /api/tests/categories — category names for the filter chips
// (must stay above /:id, or "categories" would be read as a product id)
router.get('/categories', testController.getCategories);

// GET /api/tests/:id/components — ASMX expansion (groups/items inside a package)
// Must be above /:id so Express doesn't absorb "components" as the id segment.
router.get('/:id/components', testController.getTestComponents);

// GET /api/tests/:id — single test
router.get('/:id', testController.getTest);

module.exports = router;
