'use strict';

const db             = require('../db/database');
const llmService     = require('../services/llmService');
const { resolveKnowledge, matchDefaultQA } = require('../services/knowledgeService');

const PRONOUN_PATTERN = /\b(he|she|his|her|their|they|this (branch|test)|that (branch|test))\b/i;
const SESSION_TTL_MS  = 30 * 60 * 1000;

// Only these tables and their allowed columns are ever queried.
const TEST_COLS    = 'product_name, product_description, product_price, pre_instructions';
// Only what the chatbot actually shows: name, mobile, working hours. branch_city/
// branch_name stay filterable via WHERE even though they're not selected.
const BRANCH_COLS  = 'branch_name, branch_mobile, start_time, end_time';
// ip_branches.branch_state is only populated for a handful of rows — most branches
// were entered with it blank. Treating an unset state as "Tamil Nadu" (the lab's
// home state) lets the state/district picker surface those branches too, instead
// of silently hiding every branch that was never tagged. The two branches known
// to be outside Tamil Nadu are excluded by city so they don't get swept in.
const NON_TAMILNADU_CITIES = ['bangalore', 'bengaluru', 'thiruvananthapuram', 'trivandrum'];
function tamilNaduStateFilter(cityColumn = 'branch_city') {
    const exclude = NON_TAMILNADU_CITIES.map(c => `LOWER(${cityColumn}) NOT LIKE '%${c}%'`).join(' AND ');
    return `(branch_state IS NULL OR branch_state = '' OR LOWER(branch_state) LIKE '%tamil%nadu%') AND ${exclude}`;
}
// ip_patients / ip_clients — always scoped to the authenticated patient's own client_id (see
// buildPatientProfileQuery / buildClientAccountQuery). Never selected without a patientId.
const PATIENT_COLS = [
    'patient_name', 'patient_surname', 'patient_gender', 'patient_dob', 'patient_age',
    'patient_blood_group', 'patient_relation', 'patient_email', 'patient_mobile',
    'patient_address', 'patient_city', 'health_conditions',
];
const CLIENT_COLS = ['client_name', 'client_mobile_no', 'subscription_tier', 'client_account_status'];

// Intents that expose personal data — require a verified patientId.
const PERSONAL_INTENTS = new Set(['patient_profile_query', 'client_account_query', 'booking_query', 'technician_info_query']);
const RELATION_WORDS = 'mother|father|spouse|wife|husband|child|children|son|daughter|sister|brother';
// Generic nouns patients use instead of the word "profile" — "my information", "my
// data", "my details", "my record(s)". Requires "my" directly before the word so it
// doesn't hijack unrelated phrases like "my booking information".
const INFO_WORDS = 'info|information|data|details|records?';
const PATIENT_PROFILE_PATTERN = new RegExp(
    `\\b(family members?|my patients?|patients? (on|under|in) my account|my profile|patient profile|` +
    `my (${INFO_WORDS})|my (blood group|dob|date of birth)|my (${RELATION_WORDS})'?s?|` +
    `my family|family (${INFO_WORDS}))\\b`, 'i'
);
const CLIENT_ACCOUNT_PATTERN  = /\b(my subscription|subscription (tier|plan)|my (account status|membership)|is my account active|client account)\b/i;
// Narrower subset of PATIENT_PROFILE_PATTERN — questions that ask about someone OTHER
// than (or in addition to) the logged-in patient. Anything not matching this (e.g. plain
// "my profile", "my data", "my blood group") is scoped to the logged-in patient's own row.
const FAMILY_SCOPE_PATTERN = new RegExp(
    `\\b(family members?|patients? (on|under|in) my account|who(?:'s| is| are) (on|in|under) my account|` +
    `my (${RELATION_WORDS})'?s?|my family|family (${INFO_WORDS}))\\b`, 'i'
);
// Matches a message that is essentially ONLY a relation word ("sister", "mother?") or
// "family" — a natural short follow-up after the bot lists family members with their
// relation labels (e.g. "2. rajesh (Daughter)"). Anchored to the whole message so it
// can't hijack unrelated sentences that merely contain a relation word, e.g. "child
// health checkup".
const BARE_RELATION_PATTERN = new RegExp(`^\\s*(${RELATION_WORDS}|family)'?s?\\s*[?.!]?\\s*$`, 'i');
// "my sister" or bare "sister" — used to extract which relation was asked about.
const RELATION_PATTERN = new RegExp(`\\b(?:my\\s+)?(${RELATION_WORDS})'?s?\\b`, 'i');

// GPT's person_name extraction sometimes captures more than the bare name —
// "Kamalraj's father", "Kamalraj father's booking" — especially out of a
// Tamil→English-translated phrase, where an extra possessive/relation word rides
// along. resolveFamilyPatientId/buildPatientProfileQuery LIKE-match the DB's plain
// stored name ("kamalraj"), so any of that leftover text makes the filter match
// nothing — observed as "No family member matching 'father' found" for a question
// that named an existing family member outright. Stripped here, once, right after
// extraction, so both call sites see the cleaned name.
const PERSON_NAME_NOISE = new RegExp(
    `\\b(${RELATION_WORDS}|booking|bookings|technician|phlebotomist|profile|information|details|data|records?)\\b`, 'gi'
);
function cleanPersonName(name) {
    if (!name) return name;
    const cleaned = name
        .replace(/['']s\b/gi, '')
        .replace(PERSON_NAME_NOISE, ' ')
        .replace(/[^a-zA-Z\s]/g, ' ')
        .trim()
        .replace(/\s+/g, ' ');
    return cleaned.length >= 2 ? cleaned : name;
}
// "<relation>'s booking"/"my <relation>'s booking" (or technician) — checked ahead of
// PATIENT_PROFILE_PATTERN's broader "my <relation>'s" clause below, which would
// otherwise swallow these into a full family-profile dump instead of routing to the
// booking/technician handler (which already does its own relation disambiguation via
// _resolveTargetPatient — see answerWithLLM). Without "my", e.g. plain "father's
// booking", GPT's own classification already got this right; this only needed to
// cover the "my ..." phrasing the generic profile pattern was intercepting.
// Matched on the word STEM ("book\w*" / "techn\w*"), not the exact spelling — a
// mobile chat keyboard typo like "bookong" still needs to route correctly, and a
// strict exact-word match would silently fall back to the old profile-dump bug for
// any misspelling.
const RELATION_BOOKING_PATTERN = new RegExp(`\\b(my\\s+)?(${RELATION_WORDS})'?s?\\s+book\\w*`, 'i');
const RELATION_TECHNICIAN_PATTERN = new RegExp(`\\b(my\\s+)?(${RELATION_WORDS})'?s?\\s+techn\\w*`, 'i');

// Words that add no signal once we know a question is about ONE test's price
// ("vitamin D price", "cbc test price", "price of cbc") — stripped to recover the
// product name itself. Used below to fix two GPT entity-extraction failure modes:
// product_name left empty (buildTestQuery then silently listed ALL tests, since
// "price_query with no product_name" means "cheapest tests" generically) and
// product_name over-captured with noise words still attached ("cbc test price" —
// the literal DB column never contains "test price", so the LIKE filter matched
// nothing and the user got a false "no information" answer).
const PRICE_QUERY_NOISE_WORDS = /\b(price|prices|pricing|cost|costs|charge|charges|fee|fees|rate|rates|test|tests|of|for|the|a|an|is|what|whats|how|much|show|me|please)\b/gi;

// Booking questions — "my booking(s)", "booking details/info/status", "latest/recent
// booking(s)", "last/past/previous [N] bookings", "track my booking". Deliberately
// excludes bare "book" / "book a test" so it doesn't collide with the Book Test flow.
const COUNT_WORD = '\\d+|one|two|three|four|five|six|seven|eight|nine|ten|couple(?: of)?|few';
const BOOKING_QUERY_PATTERN = new RegExp(
    `\\b(my bookings?|bookings?\\s*(details|info(rmation)?|status|history)|` +
    `(latest|recent)\\s*bookings?|(last|past|previous)\\s*(${COUNT_WORD})?\\s*bookings?|` +
    `track my booking|booking ref(erence)?|(all|show|list)\\s*(my\\s*)?bookings)\\b`, 'i'
);
// Subset of BOOKING_QUERY_PATTERN meaning "show more than just the latest one" — either
// an explicit request for everything, or any "last/past/previous/recent bookings" phrasing
// (with or without an explicit count, which is separately extracted below).
const BOOKING_HISTORY_PATTERN = new RegExp(
    `\\b(booking history|all (my )?bookings|past bookings|previous bookings|list (my )?bookings|` +
    `show (all )?(my )?bookings|(latest|recent) bookings|(last|past|previous)\\s*(${COUNT_WORD})?\\s*bookings)\\b`, 'i'
);
// Extracts an explicit count from "last two bookings" / "past 3 bookings" / "last couple
// of bookings" etc., so we return exactly that many rather than defaulting to 20.
const BOOKING_LIMIT_PATTERN = new RegExp(`\\b(?:last|latest|past|previous|recent)\\s+(${COUNT_WORD})\\s+bookings?\\b`, 'i');
const BOOKING_NUMBER_WORDS = {
    one: 1, two: 2, three: 3, four: 4, five: 5,
    six: 6, seven: 7, eight: 8, nine: 9, ten: 10,
    couple: 2, few: 3,
};

// ip_technicians — the technician assigned to one of the patient's own bookings, joined
// via ip_bookings.technician_id. Never selected without a patientId, and always scoped to
// a booking that belongs to that patient (see answerTechnicianQuery).
const TECHNICIAN_COLS = [
    'technician_code', 'specialization', 'certifications', 'tech_age',
    'tech_city', 'is_available', 'technician_active',
];
// "technician info", "who is my technician", "which technician", "assigned technician".
// Both words: the role is shown as "Phlebotomist", customers may still say "technician".
const TECHNICIAN_QUERY_PATTERN = /\b((?:technician|phlebotomist)\s*(info(rmation)?|details|name|contact|status)|who(?:'s| is) my (?:technician|phlebotomist)|which (?:technician|phlebotomist)|assigned (?:technician|phlebotomist)|my (?:technician|phlebotomist))\b/i;

// "branch locations", "show all branches", "branches in Coimbatore" etc. Checked
// unconditionally (not gated on intent === 'general') because GPT-3.5 was observed
// misclassifying these directly as test_query, which skipped branch routing entirely
// and returned an unrelated "all tests" list instead (see answerWithLLM below).
const BRANCH_QUERY_PATTERN = /\bbranch(es)?\b/i;
// Fallback city extraction for a direct typed branch question ("branches in
// Coimbatore") when GPT's entity extraction comes back empty — only tried when
// entities.city/branch_name are both unset, so it never overrides a real extraction.
const BRANCH_CITY_FALLBACK_PATTERNS = [
    /\bbranch(?:es)?\s+(?:in|at|near|around)\s+([a-zA-Z][a-zA-Z\s]{1,24}?)\s*[.?!]*$/i,
    /\b(?:in|at|near|around)\s+([a-zA-Z][a-zA-Z\s]{1,24}?)\s+branch(?:es)?\b/i,
];
// A city/branch-name typed directly before "branch(es)" with no preposition
// ("Coimbatore branch details", "Trichy branches") — tried only after the
// prepositional patterns above miss. Filtered against a stopword list so generic
// phrasing ("nearest branch", "show all branches", "any branch") isn't mistaken
// for a city name.
const BRANCH_CITY_BARE_PATTERN = /\b([a-zA-Z]{3,20})\s+branch(?:es)?\b/i;
// Also used to reject the prepositional patterns' capture — "branch near me" would
// otherwise extract "me" as a city.
const BRANCH_CITY_STOPWORDS = new Set([
    'the', 'a', 'an', 'all', 'any', 'some', 'every', 'each', 'other', 'another',
    'nearest', 'near', 'nearby', 'local', 'your', 'our', 'my', 'this', 'that',
    'these', 'those', 'which', 'what', 'show', 'list', 'find', 'locate',
    'display', 'available', 'new', 'me', 'us', 'you', 'here', 'there', 'it',
]);
// A booking reference mentioned in the question — used to scope a technician
// (or booking) lookup to that specific booking instead of the latest.
// change_booking_ref_to_sequential.sql renumbers EVERY booking (old and
// new, every source) into one plain 8-digit sequence starting at 10000001
// — no booking will have the old "BK-..." format after that migration
// runs. BOOKING_REF_PATTERN is kept only as a defensive fallback (e.g. if
// this ever runs against a pre-migration snapshot/backup) — it should
// normally never match live data going forward. The real, current format
// is matched by BOOKING_REF_NUMERIC_PATTERN: an exact 8-digit bare number
// is unambiguous — comfortably shorter than a 10-digit Indian mobile
// number (so "my number is 9876543210" doesn't false-positive-match) and
// longer than a real booking_id will be for the foreseeable lifetime of
// this business — so it's matched directly, unlike
// BOOKING_ID_MENTION_PATTERN below which needs the word "booking" nearby
// to avoid false positives on smaller numbers.
const BOOKING_REF_PATTERN = /\bBK[-A-Z0-9]*\d+\b/i;
const BOOKING_REF_NUMERIC_PATTERN = /\b(\d{8})\b/;
// A bare booking id mentioned as "booking 87" / "booking id 101" / "booking #101".
const BOOKING_ID_MENTION_PATTERN = /\bbooking\s*(?:id|#)?\s*[:#]?\s*(\d+)\b/i;

class LLMRetriever {
    constructor() {
        this.sessions = new Map();
        setInterval(() => this._pruneExpiredSessions(), 10 * 60 * 1000);
    }

    _getSession(sessionId) {
        if (!this.sessions.has(sessionId)) {
            this.sessions.set(sessionId, {
                lastProductName: null,
                lastBranchName:  null,
                lastCity:        null,
                lastIntent:      null,
                lastActive:      Date.now(),
                // Set by _resolveTargetPatient when a booking/technician question
                // matched more than one family member — remembers the original
                // question so a bare-name follow-up reply ("yuvan") can re-run it
                // instead of being classified as a brand-new, unrelated question.
                pendingClarification: null,
                // Set by _answerBranchStatePicker when a branch question had no
                // city/name filter — the next bare-name reply ("Singapore") is
                // treated directly as the state to filter branches by.
                pendingBranchStateSelection: false,
                // Set by _answerBranchDistrictPicker (Tamil Nadu only) — holds the
                // state text so the next bare-name reply ("Salem") is treated as
                // the district to filter that state's branches by.
                pendingBranchDistrictSelection: null,
            });
            console.log(`🆕 New session: ${sessionId}`);
        }
        const s = this.sessions.get(sessionId);
        s.lastActive = Date.now();
        return s;
    }

    _updateSession(sessionId, intent, entities) {
        const s = this._getSession(sessionId);
        s.lastIntent = intent;
        if (entities.product_name) s.lastProductName = entities.product_name;
        if (entities.branch_name)  s.lastBranchName  = entities.branch_name;
        if (entities.city)         s.lastCity        = entities.city;
    }

    _resolveContext(sessionId, question, entities) {
        const resolved = { ...entities };
        if (!PRONOUN_PATTERN.test(question)) return resolved;
        const s = this._getSession(sessionId);
        if (!resolved.product_name && s.lastProductName) {
            resolved.product_name = s.lastProductName;
            console.log(`🔗 [${sessionId}] Pronoun → product: "${resolved.product_name}"`);
        }
        if (!resolved.city && s.lastCity) {
            resolved.city = s.lastCity;
            console.log(`🔗 [${sessionId}] Pronoun → city: "${resolved.city}"`);
        }
        return resolved;
    }

    // A short reply with none of the strong intent keywords in it — the shape of
    // an answer to "could you specify which one by name?" ("yuvan"), not a new,
    // unrelated question. Deliberately conservative (short + no intent keywords)
    // so a genuinely new question during the same session isn't hijacked.
    _looksLikeNameReply(text) {
        const t = text.trim();
        if (!t || t.split(/\s+/).length > 4) return false;
        return !(BOOKING_QUERY_PATTERN.test(t) || TECHNICIAN_QUERY_PATTERN.test(t) ||
                 PATIENT_PROFILE_PATTERN.test(t) || CLIENT_ACCOUNT_PATTERN.test(t));
    }

    _pruneExpiredSessions() {
        const now = Date.now();
        let pruned = 0;
        for (const [id, s] of this.sessions.entries()) {
            if (now - s.lastActive > SESSION_TTL_MS) { this.sessions.delete(id); pruned++; }
        }
        if (pruned > 0) console.log(`🧹 Pruned ${pruned} expired session(s)`);
    }

    async answerWithLLM(question, sessionId, opts = {}) {
        console.log(`🤖 [${sessionId}] Processing: "${question}"`);
        const skipKnowledge = opts.skipKnowledge === true;
        const patientId     = opts.patientId || null;
        const session       = this._getSession(sessionId);

        // Resuming a pending "which district?" branch picker (Tamil Nadu only) —
        // a short bare-name reply ("Salem") answers it directly.
        if (session.pendingBranchDistrictSelection && this._looksLikeNameReply(question)) {
            const state = session.pendingBranchDistrictSelection;
            session.pendingBranchDistrictSelection = null;
            session.pendingBranchStateSelection = false;
            session.pendingClarification = null;
            return await this._answerBranchesInState(state, sessionId, question.trim());
        }
        session.pendingBranchDistrictSelection = null;

        // Resuming a pending "which state?" branch picker — a short bare-name
        // reply ("Singapore") answers it directly, no re-classification needed.
        if (session.pendingBranchStateSelection && this._looksLikeNameReply(question)) {
            session.pendingBranchStateSelection = false;
            session.pendingClarification = null;
            return await this._answerBranchesForState(question.trim(), sessionId);
        }
        session.pendingBranchStateSelection = false;

        // Resuming a pending "which family member?" disambiguation — a short
        // bare-name reply ("yuvan") doesn't itself contain any booking/technician
        // keywords, so re-run classification on the ORIGINAL question instead
        // (which will naturally re-derive booking_query + relation="father"),
        // carrying the reply forward as entities.person_name to narrow it down.
        let forcedPersonName = null;
        if (session.pendingClarification && this._looksLikeNameReply(question)) {
            forcedPersonName = question.trim();
            question = session.pendingClarification.originalQuestion;
        }
        session.pendingClarification = null;

        // ── 0. Static FAQ short-circuit ────────────────────────────────────────
        // Pure in-memory substring matching — no LLM call, so it's cheap enough to
        // run unconditionally, BEFORE intent classification. Previously this only
        // ran after parseIntent and was skipped outright for any DB-shaped intent
        // (isDBIntent below), so a misclassification (e.g. GPT guessing test_query
        // for "is my report ready") silently swallowed the canned FAQ answer and
        // fell through to an unrelated DB query instead.
        if (!skipKnowledge) {
            const staticAnswer = matchDefaultQA(question);
            if (staticAnswer) {
                this._updateSession(sessionId, 'default_qa', {});
                llmService.saveToMemory(sessionId, question, staticAnswer);
                return {
                    question,
                    answer: staticAnswer,
                    context_used: {
                        intent: 'default_qa', used_llm: false, is_general: true,
                        from_cache: false, source: 'default_qa', session_id: sessionId
                    }
                };
            }
        }

        const isPronoun     = PRONOUN_PATTERN.test(question);

        // ── 1. Parse intent ────────────────────────────────────────────────────
        const intentData = !isPronoun ? await llmService.parseIntent(question) : null;
        const DB_INTENTS = new Set(['test_query', 'branch_query', 'patient_profile_query', 'client_account_query', 'booking_query', 'technician_info_query']);
        const isDBIntent = intentData && DB_INTENTS.has(intentData.intent);

        // ── 2. Quick return for general greeting/chitchat ─────────────────────
        if (intentData?.intent === 'general' && intentData.general_response) {
            return {
                question,
                answer: intentData.general_response,
                context_used: { intent: 'general', used_llm: true, is_general: true, from_cache: false }
            };
        }

        // ── 3. Knowledge base (static QA + website) — skipped for DB intents ─
        if (!isPronoun && !skipKnowledge && !isDBIntent) {
            const knowledge = await resolveKnowledge(question);
            if (knowledge) {
                console.log(`📖 [${sessionId}] Answered from ${knowledge.source}`);
                return {
                    question,
                    answer: knowledge.answer,
                    context_used: {
                        intent: knowledge.source, used_llm: knowledge.source === 'general_knowledge',
                        is_general: true, from_cache: false, source: knowledge.source, session_id: sessionId
                    }
                };
            }
        }

        const entities  = this._resolveContext(sessionId, question, intentData?.entities || {});
        if (forcedPersonName) entities.person_name = forcedPersonName;

        // ── Intent safety-nets ─────────────────────────────────────────────────
        const qLow   = question.toLowerCase();
        let intent   = intentData?.intent || 'test_query';

        // Personal-data phrasing always overrides the LLM's guess, regardless of what
        // it classified the question as. GPT-3.5 was found to misclassify these newer
        // intents as test_query outright (not just 'general'), so gating this behind
        // `intent === 'general'` let questions like "show my profile" fall through to
        // buildTestQuery and return a random test list instead of the patient's data.
        if (RELATION_BOOKING_PATTERN.test(question)) {
            intent = 'booking_query';
        } else if (RELATION_TECHNICIAN_PATTERN.test(question)) {
            intent = 'technician_info_query';
        } else if (PATIENT_PROFILE_PATTERN.test(question) || BARE_RELATION_PATTERN.test(question)) {
            intent = 'patient_profile_query';
        } else if (CLIENT_ACCOUNT_PATTERN.test(question)) {
            intent = 'client_account_query';
        } else if (TECHNICIAN_QUERY_PATTERN.test(question)) {
            intent = 'technician_info_query';
        } else if (BOOKING_QUERY_PATTERN.test(question)) {
            intent = 'booking_query';
        } else if (BRANCH_QUERY_PATTERN.test(question)) {
            intent = 'branch_query';
        } else if (intent === 'general') {
            if (/\b(package[s]?|test[s]?|panel|checkup|health screen)\b/.test(qLow)) {
                intent = 'test_query';
            }
        }

        // Generic-listing safety-net: clear bad keywords like "available tests", "show all"
        const GENERIC_LIST_TESTS = /\b(show|list|display|what|all)\b.*\b(tests?|packages?|available)\b|\b(tests?|packages?)\b.*(available|all)\b/i;
        const BAD_KEYWORDS       = /^(available\s*tests?|all\s*tests?|show\s*all|list\s*all|tests?|packages?)$/i;
        // GENERIC_LIST_TESTS also matches a category question shaped like "what
        // tests are available for thyroid?" (it has "what"..."available" same as
        // a true generic listing) — CATEGORY_QUALIFIER_PATTERN keeps the nulling
        // below from wiping out a real "thyroid" keyword GPT already extracted
        // just because the sentence also happens to contain "available".
        const CATEGORY_QUALIFIER_PATTERN = /\b(for|related to|about|regarding)\s+\S/i;
        if (intent === 'test_query' && entities.keyword && BAD_KEYWORDS.test(entities.keyword.trim())) {
            entities.keyword = null;
        }
        if (intent === 'test_query' && GENERIC_LIST_TESTS.test(question) && !entities.product_name &&
            !CATEGORY_QUALIFIER_PATTERN.test(question)) {
            entities.keyword = null;
        }

        // Specific-test price safety-net — only when GPT flagged this as being about
        // ONE test's price (or already attempted a product_name), never for a plain
        // listing request, so "show all available tests" is untouched.
        if (intent === 'test_query' && !entities.keyword && (entities.price_query || entities.product_name)) {
            const cleaned = (entities.product_name || question)
                .replace(PRICE_QUERY_NOISE_WORDS, ' ')
                .replace(/[^a-zA-Z0-9\s]/g, ' ')
                .trim()
                .replace(/\s+/g, ' ');
            if (cleaned.length >= 2) entities.product_name = cleaned;
        }

        // Personal-data intents require a verified patient — reject without patientId
        if (PERSONAL_INTENTS.has(intent) && !patientId) {
            const messages = {
                patient_profile_query: '🔐 To view patient/family profile details, please make sure you are logged in.',
                client_account_query:  '🔐 To view your account/subscription details, please make sure you are logged in.',
                booking_query:         '🔐 To view your booking details, please make sure you are logged in.',
                technician_info_query: '🔐 To view phlebotomist details, please make sure you are logged in.',
            };
            return {
                question,
                answer: messages[intent],
                context_used: { intent, error: 'no_patient_id', from_cache: false, session_id: sessionId }
            };
        }

        // Regex fallback for relation extraction — GPT's entity extraction for
        // relation/person_name isn't reliable enough alone. Feeds both the family-scope
        // profile lookup below and the booking/technician family-member resolution.
        if (!entities.relation) {
            const relMatch = question.match(RELATION_PATTERN);
            if (relMatch) entities.relation = relMatch[1];
        }
        if (entities.person_name) {
            entities.person_name = cleanPersonName(entities.person_name);
        }

        // Bookings span 3 tables (ip_bookings + ip_available_slots for the exact slot
        // time, ip_booking_items, ip_booking_documents) and need multiple queries, so it
        // gets its own handler instead of the single-SQL build/execute/format pipeline
        // used below for the other intents.
        if (intent === 'booking_query') {
            const { targetPatientId, subjectName, failMessage } = await this._resolveTargetPatient(patientId, entities, sessionId, question);
            if (failMessage) {
                return { question, answer: failMessage, context_used: { intent, from_cache: false, session_id: sessionId } };
            }
            const explicitLimit = this._extractBookingLimit(question);
            const isHistory = !!explicitLimit || BOOKING_HISTORY_PATTERN.test(question) || entities.booking_history === true;
            const { answer, dataFound } = await this.answerBookingQuery(targetPatientId, isHistory, explicitLimit, subjectName);
            this._updateSession(sessionId, intent, entities);
            llmService.saveToMemory(sessionId, question, answer);
            return {
                question,
                answer,
                context_used: {
                    intent, entities: { booking_history: isHistory }, data_found: dataFound,
                    used_llm: false, is_general: false, from_cache: false, session_id: sessionId
                }
            };
        }

        // Technician info joins ip_bookings (to find/verify the booking + its
        // technician_id, scoped to this patient) with ip_technicians (the actual profile)
        // — a second table the generic single-SQL pipeline below doesn't support.
        if (intent === 'technician_info_query') {
            const { targetPatientId, subjectName, failMessage } = await this._resolveTargetPatient(patientId, entities, sessionId, question);
            if (failMessage) {
                return { question, answer: failMessage, context_used: { intent, from_cache: false, session_id: sessionId } };
            }
            const bookingRef = question.match(BOOKING_REF_PATTERN)?.[0]
                || question.match(BOOKING_REF_NUMERIC_PATTERN)?.[1]
                || null;
            const bookingIdMention = bookingRef ? null : (question.match(BOOKING_ID_MENTION_PATTERN)?.[1] || null);
            const { answer, dataFound } = await this.answerTechnicianQuery(targetPatientId, bookingRef, bookingIdMention, subjectName);
            this._updateSession(sessionId, intent, entities);
            llmService.saveToMemory(sessionId, question, answer);
            return {
                question,
                answer,
                context_used: {
                    intent, entities: { booking_ref: bookingRef, booking_id: bookingIdMention }, data_found: dataFound,
                    used_llm: false, is_general: false, from_cache: false, session_id: sessionId
                }
            };
        }

        // Branch locations — a city/name filter runs the direct query as before; a
        // fully generic question ("where are your branches") shows a state picker
        // instead of dumping every branch (see _answerBranchStatePicker).
        if (intent === 'branch_query') {
            // GPT's entity extraction is unreliable for a direct typed location
            // question, especially when `intent` itself just got corrected by the
            // safety net above — fall back to pulling a city out of the question
            // text so "show all branches in Coimbatore" doesn't silently drop to
            // the generic state picker instead of the Coimbatore branch list.
            if (!entities.city && !entities.branch_name) {
                for (const pattern of BRANCH_CITY_FALLBACK_PATTERNS) {
                    const m = question.match(pattern);
                    if (m && !BRANCH_CITY_STOPWORDS.has(m[1].trim().toLowerCase())) {
                        entities.city = m[1].trim();
                        break;
                    }
                }
            }
            // No preposition in the question at all ("Coimbatore branch details") —
            // try the bare "<word> branch(es)" pattern, rejecting generic words so
            // "nearest branch" / "show all branches" still fall through to the picker.
            if (!entities.city && !entities.branch_name) {
                const m = question.match(BRANCH_CITY_BARE_PATTERN);
                if (m && !BRANCH_CITY_STOPWORDS.has(m[1].toLowerCase())) {
                    entities.city = m[1].trim();
                }
            }
            let result;
            if (entities.city || entities.branch_name) {
                const sql = this.buildBranchQuery(entities);
                let data = [], error = null;
                try {
                    console.log(`🔍 SQL: ${sql}`);
                    const [rows] = await db.pool.execute(sql);
                    data = rows;
                } catch (err) {
                    error = err.message;
                    console.error('Branch query error:', err);
                }
                result = {
                    answer: this.formatBranchInfo(data, error),
                    context_used: {
                        intent, entities, data_found: data.length,
                        used_llm: false, is_general: false, from_cache: false, session_id: sessionId
                    }
                };
            } else {
                result = await this._answerBranchStatePicker(sessionId);
            }
            this._updateSession(sessionId, intent, entities);
            llmService.saveToMemory(sessionId, question, result.answer);
            return { question, ...result };
        }

        // "my profile" / "my blood group" → the logged-in patient's own row only.
        // "family members" / "my mother's ..." → join across client_id to include
        // everyone registered under the same account.
        const isFamilyScope = intent === 'patient_profile_query' &&
            (FAMILY_SCOPE_PATTERN.test(question) || !!entities.relation || !!entities.person_name);

        // A generic "show all available tests/packages" style question (no specific
        // test named, no category/condition attached either) — uses the curated
        // ip_chatbot_packages list instead of buildTestQuery's generic ip_products
        // listing, since the chatbot's list is meant to show only those hand-picked
        // products, in their configured sort_order, not an arbitrary sample of
        // ip_products. "tests" and "packages" trigger it the same way — the schema
        // prompt itself treats them as synonyms for this same table.
        //
        // Belt-and-suspenders: CATEGORY_QUALIFIER_PATTERN already keeps the
        // nulling above from wiping out a real keyword, but re-checking it here
        // too means a stray "for X" that genuinely has no matching keyword
        // (a category GPT didn't recognize at all) still skips the packages
        // list instead of showing it for an unrecognized category question.
        const isChatbotPackagesListing = intent === 'test_query' &&
            !entities.product_name && !entities.keyword && !CATEGORY_QUALIFIER_PATTERN.test(question) &&
            /\b(packages?|tests?)\b/i.test(question);

        const sql = intent === 'patient_profile_query'
            ? this.buildPatientProfileQuery(entities, patientId, isFamilyScope)
            : intent === 'client_account_query'
                ? this.buildClientAccountQuery(patientId)
                : isChatbotPackagesListing
                    ? this.buildChatbotPackagesQuery()
                    : this.buildTestQuery(entities);
        const queryType = intent;

        let data  = [];
        let error = null;

        if (sql) {
            try {
                console.log(`🔍 SQL: ${sql}`);
                const [rows] = await db.pool.execute(sql);
                data = rows;
                console.log(`✅ ${data.length} results`);
            } catch (err) {
                error = err.message;
                console.error('Query error:', err);
            }
        }

        // Personal-data intents get dedicated formatters — no LLM needed, keeps PII
        // out of the general-purpose prompt and avoids noisy/inconsistent formatting.
        // (branch_query has its own dedicated block above and never reaches here.)
        // The curated packages list also bypasses the LLM formatter so its
        // sort_order is shown exactly as configured, never reshuffled.
        const formattedResponse = (intent === 'patient_profile_query')
            ? this.formatPatientProfile(data, error, isFamilyScope)
            : (intent === 'client_account_query')
                ? this.formatClientAccount(data, error)
                : isChatbotPackagesListing
                    ? this.formatChatbotPackages(data, error)
                    : await llmService.formatResponse(question, intent, entities, data, error);

        this._updateSession(sessionId, intent, entities);
        llmService.saveToMemory(sessionId, question, formattedResponse);

        const result = {
            question,
            answer: formattedResponse,
            context_used: {
                intent, entities, data_found: data.length,
                used_llm: true, is_general: false, from_cache: false,
                context_resolved: isPronoun, session_id: sessionId
            }
        };

        return result;
    }

    // ── Query builders ─────────────────────────────────────────────────────────

    buildTestQuery(entities) {
        const conditions = [];

        if (entities.product_name) {
            conditions.push(`LOWER(product_name) LIKE '%${entities.product_name.toLowerCase().replace(/'/g, "''")}%'`);
        }
        if (entities.keyword) {
            conditions.push(`(LOWER(product_name) LIKE '%${entities.keyword.toLowerCase().replace(/'/g, "''")}%' OR LOWER(product_description) LIKE '%${entities.keyword.toLowerCase().replace(/'/g, "''")}%')`);
        }
        if (entities.fasting_query) {
            // A specific test was named ("does CBC need fasting?") — answer about
            // THAT test, not a generic "has some prep instructions" list. Previously
            // this branch ignored product_name/keyword entirely, so a named-test
            // fasting question always returned up to 20 unrelated tests instead.
            if (conditions.length > 0) {
                return `SELECT ${TEST_COLS} FROM ip_products WHERE (${conditions.join(' OR ')}) AND product_active = 1 LIMIT 20`;
            }
            // No specific test named — list tests that have pre_instructions (fasting/preparation info)
            return `SELECT ${TEST_COLS} FROM ip_products WHERE pre_instructions IS NOT NULL AND pre_instructions != '' AND product_active = 1 LIMIT 20`;
        }
        if (entities.price_query && conditions.length === 0) {
            return `SELECT ${TEST_COLS} FROM ip_products WHERE product_active = 1 ORDER BY product_price ASC LIMIT 20`;
        }
        if (conditions.length === 0) {
            return `SELECT ${TEST_COLS} FROM ip_products WHERE product_active = 1 LIMIT 20`;
        }
        return `SELECT ${TEST_COLS} FROM ip_products WHERE (${conditions.join(' OR ')}) AND product_active = 1`;
    }

    // Only the products an admin has curated into ip_chatbot_packages, in the
    // order they configured — not every ip_products row that happens to look
    // like a package. See formatChatbotPackages() for how the ordering is kept.
    buildChatbotPackagesQuery() {
        return `SELECT p.product_name, p.product_price
                FROM ip_chatbot_packages cp
                JOIN ip_products p ON p.product_id = cp.product_id
                WHERE p.product_active = 1
                ORDER BY cp.sort_order ASC`;
    }

    buildBranchQuery(entities) {
        if (entities.city) {
            return `SELECT ${BRANCH_COLS} FROM ip_branches WHERE LOWER(branch_city) LIKE '%${entities.city.toLowerCase().replace(/'/g, "''")}%' AND branch_active = 1`;
        }
        if (entities.branch_name) {
            return `SELECT ${BRANCH_COLS} FROM ip_branches WHERE LOWER(branch_name) LIKE '%${entities.branch_name.toLowerCase().replace(/'/g, "''")}%' AND branch_active = 1`;
        }
        return `SELECT ${BRANCH_COLS} FROM ip_branches WHERE branch_active = 1 ORDER BY branch_name`;
    }

    // "my profile" (familyScope=false) → just the logged-in patient's own row.
    // "family members" / "my mother's ..." (familyScope=true) → resolves the client_id
    // via a self-join and returns every (non-deleted) patient row under that same
    // client_id — i.e. the account holder plus any family members they registered.
    // Never exposes another client's patients either way.
    buildPatientProfileQuery(entities, patientId, familyScope) {
        if (!patientId) return null;
        const pid = String(patientId).replace(/'/g, "''");

        if (!familyScope) {
            const cols = PATIENT_COLS.map(c => `p.${c}`).join(', ');
            return `SELECT ${cols} FROM ip_patients p WHERE p.patient_id = '${pid}' AND p.deleted_at IS NULL LIMIT 1`;
        }

        const cols = PATIENT_COLS.map(c => `p2.${c}`).join(', ');
        const conditions = [`p1.patient_id = '${pid}'`, 'p2.deleted_at IS NULL'];

        if (entities.relation) {
            conditions.push(`LOWER(p2.patient_relation) LIKE '%${entities.relation.toLowerCase().replace(/'/g, "''")}%'`);
        }
        if (entities.person_name) {
            const n = entities.person_name.toLowerCase().replace(/'/g, "''");
            conditions.push(`(LOWER(p2.patient_name) LIKE '%${n}%' OR LOWER(p2.patient_surname) LIKE '%${n}%')`);
        }

        return `SELECT ${cols} FROM ip_patients p1 ` +
               `JOIN ip_patients p2 ON p2.client_id = p1.client_id ` +
               `WHERE ${conditions.join(' AND ')} LIMIT 20`;
    }

    // Resolves the client account (subscription/status) tied to the logged-in patient.
    buildClientAccountQuery(patientId) {
        if (!patientId) return null;
        const pid  = String(patientId).replace(/'/g, "''");
        const cols = CLIENT_COLS.map(c => `c.${c}`).join(', ');
        return `SELECT ${cols} FROM ip_clients c ` +
               `JOIN ip_patients p ON p.client_id = c.client_id ` +
               `WHERE p.patient_id = '${pid}' LIMIT 1`;
    }

    // "father's booking" / "my son's technician" — resolves a specific family member's
    // own patient_id by joining off the logged-in patient's client_id, same pattern as
    // buildPatientProfileQuery's family-scope branch. Returns a tri-state result so
    // callers can distinguish a clean match from "no such relation" vs "ambiguous".
    async resolveFamilyPatientId(selfPatientId, relation, personName) {
        if (!selfPatientId || (!relation && !personName)) return { status: 'not_found' };
        const pid = String(selfPatientId).replace(/'/g, "''");
        const conditions = [`p1.patient_id = '${pid}'`, 'p2.deleted_at IS NULL'];

        if (relation) {
            conditions.push(`LOWER(p2.patient_relation) LIKE '%${relation.toLowerCase().replace(/'/g, "''")}%'`);
        }
        if (personName) {
            const n = personName.toLowerCase().replace(/'/g, "''");
            conditions.push(`(LOWER(p2.patient_name) LIKE '%${n}%' OR LOWER(p2.patient_surname) LIKE '%${n}%')`);
        }

        const sql = `SELECT p2.patient_id, p2.patient_name, p2.patient_surname, p2.patient_relation ` +
            `FROM ip_patients p1 JOIN ip_patients p2 ON p2.client_id = p1.client_id ` +
            `WHERE ${conditions.join(' AND ')} LIMIT 20`;

        let rows = [];
        try {
            console.log(`🔍 SQL: ${sql}`);
            [rows] = await db.pool.execute(sql);
        } catch (err) {
            console.error('Family resolution query error:', err);
            return { status: 'error' };
        }

        if (rows.length === 0) {
            // Distinguish "no family members registered at all" from "you have
            // family members, just none matching this relation/name" — the first
            // deserves a plainer, more accurate reply than a generic no-match one.
            try {
                const countSql = `SELECT COUNT(*) AS cnt FROM ip_patients p1 ` +
                    `JOIN ip_patients p2 ON p2.client_id = p1.client_id ` +
                    `WHERE p1.patient_id = '${pid}' AND p2.deleted_at IS NULL AND p2.patient_id != '${pid}'`;
                const [[{ cnt }]] = await db.pool.execute(countSql);
                if (Number(cnt) === 0) return { status: 'no_family' };
            } catch (err) {
                console.error('Family count query error:', err);
            }
            return { status: 'not_found' };
        }

        const named = (r) => [r.patient_name, r.patient_surname].filter(Boolean).join(' ') || 'Unnamed';
        if (rows.length > 1) {
            return { status: 'ambiguous', candidates: rows.map(r => ({ patientId: r.patient_id, name: named(r) })) };
        }
        return { status: 'resolved', patientId: rows[0].patient_id, name: named(rows[0]) };
    }

    // Shared by booking_query/technician_info_query: if the question named a specific
    // family member, resolve their own patient_id via resolveFamilyPatientId; otherwise
    // the logged-in patient's own id is used untouched. On zero/ambiguous matches,
    // returns failMessage so the caller can short-circuit instead of querying at all.
    // On ambiguous, also remembers the original question in the session so a
    // bare-name follow-up reply can resume it (see _looksLikeNameReply).
    async _resolveTargetPatient(patientId, entities, sessionId, question) {
        if (!entities.relation && !entities.person_name) {
            return { targetPatientId: patientId, subjectName: null };
        }
        const resolved = await this.resolveFamilyPatientId(patientId, entities.relation, entities.person_name);
        if (resolved.status === 'resolved') {
            return { targetPatientId: resolved.patientId, subjectName: resolved.name };
        }
        const who = entities.relation || entities.person_name;
        if (resolved.status === 'ambiguous') {
            this._getSession(sessionId).pendingClarification = { originalQuestion: question };
            const names = resolved.candidates.map(c => c.name).join(', ');
            return { failMessage: `👨‍👩‍👧‍👦 More than one match for "${who}": ${names}. Could you specify which one by name?` };
        }
        if (resolved.status === 'no_family') {
            return { failMessage: `👨‍👩‍👧‍👦 You don't have any family members added to your account yet.` };
        }
        if (resolved.status === 'not_found') {
            return { failMessage: `🔍 No family member matching "${who}" found on your account. Please contact us at 0422 4354242.` };
        }
        return { failMessage: `⚠️ Could not resolve family member. Please try again or call 0422 4354242.` };
    }

    // Parses an explicit count out of "last two bookings" / "past 3 bookings" / "last
    // couple of bookings" — returns null if the question didn't name a specific count
    // (caller then falls back to 1 for the latest, or 20 for a full history).
    _extractBookingLimit(question) {
        const m = question.match(BOOKING_LIMIT_PATTERN);
        if (!m) return null;
        const raw = m[1].toLowerCase().replace(/\s+of$/, '');
        const n = /^\d+$/.test(raw) ? parseInt(raw, 10) : BOOKING_NUMBER_WORDS[raw];
        return (n && n > 0) ? Math.min(n, 20) : null;
    }

    // Bookings, scoped strictly to this patient_id (not the whole family/client_id —
    // only the particular patient's own bookings; the caller — _resolveTargetPatient —
    // already picked which patient_id that is, self or a named family member).
    // Resolves the exact appointment slot via ip_available_slots (ip_bookings only
    // stores the slot id), then pulls the line items and a document count for each
    // booking found. Runs as several queries rather than one big join so item/document
    // rows never duplicate the booking row (and so "no items" doesn't silently drop a
    // booking via INNER JOIN).
    async answerBookingQuery(patientId, isHistory, explicitLimit, subjectName) {
        if (!patientId) return { answer: '🔐 To view your booking details, please make sure you are logged in.', dataFound: 0 };
        const pid = String(patientId).replace(/'/g, "''");
        const limit = explicitLimit || (isHistory ? 20 : 1);

        const bookingCols = 'b.booking_id, b.booking_ref, b.booking_date, b.booking_type, b.status, ' +
            'b.payment_status, b.amount_paid, b.amount_due, b.total_amount, b.discount_amount, ' +
            'b.discount_reason, b.city, b.postal_code, b.technician_id, b.technician_name, ' +
            'avs.slot_date, avs.slot_time';
        // booking_date alone is not a reliable "latest" key — multiple bookings can share
        // the same booking_date, and MySQL's tie-break order for equal ORDER BY values is
        // undefined, so LIMIT 1 could return any of them. created_at is the actual
        // insertion timestamp; booking_id (auto-increment PK) is a secondary tie-break for
        // the rare case two rows share the same created_at.
        const bookingSql = `SELECT ${bookingCols} FROM ip_bookings b ` +
            `LEFT JOIN ip_available_slots avs ON avs.available_slot_id = b.available_slot_id ` +
            `WHERE b.patient_id = '${pid}' AND b.deleted_at IS NULL ` +
            `ORDER BY b.created_at DESC, b.booking_id DESC LIMIT ${limit}`;

        let bookings = [];
        try {
            console.log(`🔍 SQL: ${bookingSql}`);
            const [rows] = await db.pool.execute(bookingSql);
            bookings = rows;
        } catch (err) {
            console.error('Booking query error:', err);
            return { answer: `⚠️ Could not fetch booking information. Please try again or call 0422 4354242.`, dataFound: 0 };
        }

        if (bookings.length === 0) {
            const whoseAccount = subjectName ? `${subjectName}'s account` : 'your account';
            return { answer: `🔍 No booking found for ${whoseAccount}. Please contact us at 0422 4354242.`, dataFound: 0 };
        }

        const idList = bookings.map(b => `'${String(b.booking_id).replace(/'/g, "''")}'`).join(',');
        const itemsByBooking = new Map();
        const docCountByBooking = new Map();

        try {
            const itemsSql = 'SELECT booking_id, product_name_snapshot, quantity ' +
                `FROM ip_booking_items WHERE booking_id IN (${idList}) AND patient_id = '${pid}' AND removed_at IS NULL ` +
                'ORDER BY booking_id, booking_item_id';
            console.log(`🔍 SQL: ${itemsSql}`);
            const [itemRows] = await db.pool.execute(itemsSql);
            for (const it of itemRows) {
                if (!itemsByBooking.has(it.booking_id)) itemsByBooking.set(it.booking_id, []);
                itemsByBooking.get(it.booking_id).push(it);
            }
        } catch (err) {
            console.error('Booking items query error:', err);
        }

        try {
            const docsSql = 'SELECT booking_id, COUNT(*) AS doc_count FROM ip_booking_documents ' +
                `WHERE booking_id IN (${idList}) AND patient_id = '${pid}' GROUP BY booking_id`;
            console.log(`🔍 SQL: ${docsSql}`);
            const [docRows] = await db.pool.execute(docsSql);
            for (const d of docRows) docCountByBooking.set(d.booking_id, Number(d.doc_count) || 0);
        } catch (err) {
            console.error('Booking documents query error:', err);
        }

        const reportsByBooking = new Map();
        try {
            const reportsSql = 'SELECT booking_id, test_name, report_url, result_status ' +
                `FROM ip_test_results WHERE booking_id IN (${idList}) AND patient_id = '${pid}' ` +
                "AND report_url IS NOT NULL AND report_url != '' " +
                'ORDER BY booking_id, result_id';
            console.log(`🔍 SQL: ${reportsSql}`);
            const [reportRows] = await db.pool.execute(reportsSql);
            for (const rr of reportRows) {
                if (!reportsByBooking.has(rr.booking_id)) reportsByBooking.set(rr.booking_id, []);
                reportsByBooking.get(rr.booking_id).push(rr);
            }
        } catch (err) {
            console.error('Test results query error:', err);
        }

        return {
            answer: this.formatBookingDetails(bookings, itemsByBooking, docCountByBooking, reportsByBooking, isHistory, subjectName),
            dataFound: bookings.length,
        };
    }

    _renderBooking(b, itemsByBooking, docCountByBooking, reportsByBooking, numbered) {
        const items    = itemsByBooking.get(b.booking_id) || [];
        const docCount = docCountByBooking.get(b.booking_id) || 0;
        const reports  = reportsByBooking.get(b.booking_id) || [];
        const label    = b.booking_ref || `#${b.booking_id}`;

        const lines = [numbered ? `${numbered}. Booking ${label}` : `🧾 Booking ${label}`];
        lines.push(`   • Status: ${b.status || 'N/A'}`);
        if (b.payment_status) lines.push(`   • Payment Status: ${b.payment_status}`);
        if (b.booking_type) lines.push(`   • Type: ${b.booking_type}`);
        if (b.slot_date || b.slot_time) {
            lines.push(`   • Scheduled: ${[this._fmtDateOnly(b.slot_date), b.slot_time].filter(Boolean).join(' ')}`);
        }
        if (b.booking_date) lines.push(`   • Booked on: ${this._fmtDateOnly(b.booking_date)}`);
        lines.push(`   • Phlebotomist: ${b.technician_name || 'Nil'}`);
        if (b.city) lines.push(`   • Location: ${b.city}${b.postal_code ? ` - ${b.postal_code}` : ''}`);
        if (b.total_amount != null) {
            let amtLine = `   • Amount: ₹${b.total_amount}`;
            if (b.discount_amount) amtLine += ` (Discount: ₹${b.discount_amount}${b.discount_reason ? ` — ${b.discount_reason}` : ''})`;
            lines.push(amtLine);
        }
        if (b.amount_paid != null || b.amount_due != null) {
            lines.push(`   • Paid: ₹${b.amount_paid || 0} | Due: ₹${b.amount_due || 0}`);
        }
        if (items.length > 0) {
            lines.push('   • Tests/Items:');
            for (const it of items) {
                const name = `${it.product_name_snapshot || 'Item'}${it.quantity > 1 ? ` x${it.quantity}` : ''}`;
                lines.push(`      - ${name}`);
            }
        }
        if (docCount > 0) lines.push(`   • 📎 Documents: ${docCount} uploaded`);
        if (reports.length === 0) {
            lines.push('   • 📄 Report: Nil');
        } else {
            const uniqueUrls = [...new Set(reports.map(r => r.report_url))];
            if (uniqueUrls.length === 1) {
                lines.push(`   • 📄 Report: ${uniqueUrls[0]}`);
            } else {
                lines.push('   • 📄 Reports:');
                for (const rr of reports) {
                    lines.push(`      - ${rr.test_name || 'Test'}: ${rr.report_url}`);
                }
            }
        }
        return lines.join('\n');
    }

    formatBookingDetails(bookings, itemsByBooking, docCountByBooking, reportsByBooking, isHistory, subjectName) {
        const whose = subjectName ? `${subjectName}'s` : 'Your';
        if (!bookings || bookings.length === 0) {
            return `🔍 No booking found for ${subjectName ? `${subjectName}'s account` : 'your account'}. Please contact us at 0422 4354242.`;
        }
        if (!isHistory) {
            return `🧾 ${whose} latest booking:\n\n${this._renderBooking(bookings[0], itemsByBooking, docCountByBooking, reportsByBooking, null)}`;
        }
        const rendered = bookings.map((b, i) => this._renderBooking(b, itemsByBooking, docCountByBooking, reportsByBooking, i + 1));
        return `📋 ${whose} booking history:\n\n${rendered.join('\n\n')}`;
    }

    // Technician assigned to one of the patient's bookings — defaults to the latest
    // booking, or a specific one if the patient names a booking_ref ("BK...") or a bare
    // booking id ("booking 87"). Always re-verifies the booking belongs to this patient_id
    // before joining ip_technicians, so a booking_ref can't be used to probe another
    // patient's technician.
    async answerTechnicianQuery(patientId, bookingRef, bookingIdMention, subjectName) {
        if (!patientId) return { answer: '🔐 To view phlebotomist details, please make sure you are logged in.', dataFound: 0 };
        const pid = String(patientId).replace(/'/g, "''");

        const conditions = [`b.patient_id = '${pid}'`, 'b.deleted_at IS NULL'];
        if (bookingRef) {
            conditions.push(`b.booking_ref = '${bookingRef.replace(/'/g, "''")}'`);
        } else if (bookingIdMention) {
            conditions.push(`b.booking_id = '${String(bookingIdMention).replace(/'/g, "''")}'`);
        }

        const techCols = TECHNICIAN_COLS.map(c => `t.${c}`).join(', ');
        const sql = `SELECT b.booking_id, b.booking_ref, b.technician_id, b.technician_name, ${techCols} ` +
            `FROM ip_bookings b LEFT JOIN ip_technicians t ON t.technician_id = b.technician_id ` +
            `WHERE ${conditions.join(' AND ')} ` +
            `ORDER BY b.created_at DESC, b.booking_id DESC LIMIT 1`;

        let rows = [];
        try {
            console.log(`🔍 SQL: ${sql}`);
            [rows] = await db.pool.execute(sql);
        } catch (err) {
            console.error('Technician query error:', err);
            return { answer: `⚠️ Could not fetch phlebotomist information. Please try again or call 0422 4354242.`, dataFound: 0 };
        }

        if (rows.length === 0) {
            const scope = bookingRef ? `booking ${bookingRef}` : bookingIdMention ? `booking #${bookingIdMention}` : (subjectName ? `${subjectName}'s account` : 'your account');
            return { answer: `🔍 No booking found for ${scope}. Please contact us at 0422 4354242.`, dataFound: 0 };
        }

        return { answer: this.formatTechnicianInfo(rows[0], subjectName), dataFound: 1 };
    }

    formatTechnicianInfo(row, subjectName) {
        const label = row.booking_ref || `#${row.booking_id}`;
        const whoseBooking = subjectName ? `${subjectName}'s booking ${label}` : `booking ${label}`;
        if (!row.technician_id) {
            return `🔍 No phlebotomist has been assigned yet for ${whoseBooking}.`;
        }

        const lines = [`👷 Phlebotomist for ${whoseBooking}:`];
        lines.push(`   • Name: ${row.technician_name || 'Nil'}`);
        if (row.technician_code)   lines.push(`   • Phlebotomist Code: ${row.technician_code}`);
        if (row.specialization)    lines.push(`   • Specialization: ${row.specialization}`);
        if (row.certifications)    lines.push(`   • Certifications: ${row.certifications}`);
        if (row.tech_age != null)  lines.push(`   • Age: ${row.tech_age}`);
        if (row.tech_city)         lines.push(`   • Based in: ${row.tech_city}`);
        return lines.join('\n');
    }

    _fmtDateOnly(val) {
        if (!val) return null;
        const d = new Date(val);
        if (isNaN(d)) return null;
        return d.toLocaleDateString('en-IN', { day: '2-digit', month: 'short', year: 'numeric' });
    }

    // "09:00:00" → "9:00 AM" — same convention as branchController.js's _fmtTimeLabel.
    _fmtTimeLabel(timeStr) {
        if (!timeStr) return null;
        const [h, m] = String(timeStr).split(':').map(Number);
        if (Number.isNaN(h) || Number.isNaN(m)) return null;
        const period = h < 12 ? 'AM' : 'PM';
        const h12 = h % 12 || 12;
        return `${h12}:${String(m).padStart(2, '0')} ${period}`;
    }

    formatPatientProfile(data, error, familyScope) {
        if (error) return `⚠️ Could not fetch patient information. Please try again or call 0422 4354242.`;
        if (!data || data.length === 0) {
            return `🔍 No patient record found${familyScope ? ' for your account' : ''}. Please contact us at 0422 4354242.`;
        }

        const lines = data.map((row, i) => {
            const name = [row.patient_name, row.patient_surname].filter(Boolean).join(' ') || 'Unnamed';
            // 👤 marks this as a name line for the Tamil translate boundary
            // (voice.js) — patient names are proper nouns and must never be
            // machine-translated (observed turning "desigan" into "கருத்து",
            // the Tamil word for "opinion", instead of preserving the name).
            let line = familyScope
                ? `👤 ${i + 1}. ${name}${row.patient_relation ? ` (${row.patient_relation})` : ''}`
                : `👤 ${name}`;
            if (row.patient_gender)      line += `\n   • Gender: ${row.patient_gender}`;
            if (row.patient_age != null) line += `\n   • Age: ${row.patient_age}`;
            if (row.patient_dob)         line += `\n   • DOB: ${this._fmtDateOnly(row.patient_dob)}`;
            if (row.patient_blood_group) line += `\n   • Blood Group: ${row.patient_blood_group}`;
            if (row.patient_mobile)      line += `\n   • Mobile: ${row.patient_mobile}`;
            if (row.patient_email)       line += `\n   • Email: ${row.patient_email}`;
            if (row.patient_city)        line += `\n   • City: ${row.patient_city}`;
            if (row.health_conditions)   line += `\n   • Health Conditions: ${row.health_conditions}`;
            return line;
        });

        const heading = familyScope ? '👨‍👩‍👧‍👦 Patients on your account:' : '👤 Your profile:';
        return `${heading}\n\n${lines.join('\n\n')}`;
    }

    formatBranchInfo(data, error) {
        if (error) return `⚠️ Could not fetch branch information. Please try again or call 0422 4354242.`;
        if (!data || data.length === 0) {
            return `🔍 No branch found matching that. Please contact us at 0422 4354242.`;
        }

        const lines = data.map((row) => {
            const hours = (row.start_time && row.end_time)
                ? `${this._fmtTimeLabel(row.start_time)} - ${this._fmtTimeLabel(row.end_time)}`
                : 'N/A';
            return `🏥 ${row.branch_name || 'N/A'}\n` +
                   `   • Mobile: ${row.branch_mobile || 'N/A'}\n` +
                   `   • Working Hours: ${hours}`;
        });

        return lines.join('\n\n');
    }

    // A generic "where are your branches" / "branch locations" question with no
    // city/name filter — instead of dumping every branch, ask which state first.
    // Sets pendingBranchStateSelection so the next bare-name reply resolves via
    // _answerBranchesForState instead of going through full re-classification.
    async _answerBranchStatePicker(sessionId) {
        let states = [];
        try {
            const [rows] = await db.pool.execute(
                `SELECT DISTINCT branch_state FROM ip_branches ` +
                `WHERE branch_active = 1 AND branch_state IS NOT NULL AND branch_state <> '' ` +
                `ORDER BY branch_state`
            );
            // branch_state sometimes stores the same state inconsistently (e.g. "Tamil
            // Nadu" vs "Tamilnadu") — SQL DISTINCT treats those as different rows, so
            // dedupe here on the whitespace-stripped, lowercased form and display
            // whichever raw variant has proper word spacing.
            const groups = new Map(); // normalized key -> raw variants seen
            for (const row of rows) {
                const raw = (row.branch_state || '').trim();
                if (!raw) continue;
                const key = raw.toLowerCase().replace(/\s+/g, '');
                if (!groups.has(key)) groups.set(key, []);
                groups.get(key).push(raw);
            }
            states = [...groups.values()]
                .map(variants => (variants.find(v => /\s/.test(v)) || variants[0]).replace(/\s+/g, ' '))
                .sort((a, b) => a.localeCompare(b));
        } catch (err) {
            console.error('Branch state list query error:', err);
            return {
                answer: `⚠️ Could not fetch branch locations. Please try again or call 0422 4354242.`,
                context_used: { intent: 'branch_query', data_found: 0, used_llm: false, is_general: false, from_cache: false, session_id: sessionId }
            };
        }

        if (states.length === 0) {
            return {
                answer: `🔍 No branch locations available right now. Please contact us at 0422 4354242.`,
                context_used: { intent: 'branch_query', data_found: 0, used_llm: false, is_general: false, from_cache: false, session_id: sessionId }
            };
        }

        this._getSession(sessionId).pendingBranchStateSelection = true;
        return {
            answer: '📍 Which state would you like branches for?',
            context_used: {
                intent: 'branch_query', data_found: 0, used_llm: false, is_general: false,
                from_cache: false, session_id: sessionId, chips: states,
            }
        };
    }

    // Reached after a state is picked (chip tap or typed reply). Tamil Nadu gets
    // an extra district picker step; every other state lists its branches directly.
    async _answerBranchesForState(stateText, sessionId) {
        if (/^tamil\s*nadu$/i.test(stateText.trim())) {
            return await this._answerBranchDistrictPicker(stateText, sessionId);
        }
        return await this._answerBranchesInState(stateText, sessionId);
    }

    // Tamil Nadu only — asks which district/city before listing branches, since
    // that state has enough branches for a flat list to be unwieldy. Skips
    // straight to the branch list if there's only one district on record.
    async _answerBranchDistrictPicker(stateText, sessionId) {
        let districts = [];
        try {
            const [rows] = await db.pool.execute(
                `SELECT DISTINCT branch_city FROM ip_branches ` +
                `WHERE branch_active = 1 AND ${tamilNaduStateFilter()} ` +
                `AND branch_city IS NOT NULL AND branch_city <> ''`
            );
            // branch_city sometimes stores "Area, District" (e.g. "Peelamedu, Coimbatore")
            // and sometimes just the district ("coimbatore") — take the district alone
            // (the last comma-separated segment) and dedupe case-insensitively so every
            // area within the same district collapses into one chip. The branch list
            // filter (LIKE '%district%') already matches both forms once the chip text
            // is just the district name.
            const seen = new Map(); // lowercase district -> display-cased district
            for (const row of rows) {
                const raw = (row.branch_city || '').trim();
                if (!raw) continue;
                const parts = raw.split(',');
                const district = parts[parts.length - 1].trim();
                if (!district) continue;
                const key = district.toLowerCase();
                if (!seen.has(key)) {
                    seen.set(key, district.replace(/\b\w/g, (c) => c.toUpperCase()));
                }
            }
            districts = [...seen.values()].sort();
        } catch (err) {
            console.error('Branch district list query error:', err);
            return {
                answer: `⚠️ Could not fetch branch locations. Please try again or call 0422 4354242.`,
                context_used: { intent: 'branch_query', data_found: 0, used_llm: false, is_general: false, from_cache: false, session_id: sessionId }
            };
        }

        if (districts.length === 0) {
            return {
                answer: `🔍 No branches found in ${stateText}. Please contact us at 0422 4354242.`,
                context_used: { intent: 'branch_query', data_found: 0, used_llm: false, is_general: false, from_cache: false, session_id: sessionId }
            };
        }
        if (districts.length === 1) {
            return await this._answerBranchesInState(stateText, sessionId, districts[0]);
        }

        this._getSession(sessionId).pendingBranchDistrictSelection = stateText;
        return {
            answer: `📍 Which district in ${stateText} would you like branches for?`,
            context_used: {
                intent: 'branch_query', data_found: 0, used_llm: false, is_general: false,
                from_cache: false, session_id: sessionId, chips: districts,
            }
        };
    }

    // Branches filtered to one state, optionally narrowed to a district/city
    // within it (Tamil Nadu's picker). Reached by tapping a state/district chip
    // or typing the name as a reply while the matching pending-selection flag is set.
    async _answerBranchesInState(stateText, sessionId, cityText) {
        const isTamilNadu = /^tamil\s*nadu$/i.test(stateText.trim());
        const stateCondition = isTamilNadu
            ? tamilNaduStateFilter()
            : `LOWER(branch_state) LIKE '%${stateText.toLowerCase().replace(/'/g, "''")}%'`;
        const conditions = [stateCondition, 'branch_active = 1'];
        if (cityText) {
            const c = cityText.toLowerCase().replace(/'/g, "''");
            conditions.push(`LOWER(branch_city) LIKE '%${c}%'`);
        }
        const sql = `SELECT ${BRANCH_COLS} FROM ip_branches WHERE ${conditions.join(' AND ')} ORDER BY branch_name`;

        let data = [], error = null;
        try {
            console.log(`🔍 SQL: ${sql}`);
            const [rows] = await db.pool.execute(sql);
            data = rows;
        } catch (err) {
            error = err.message;
            console.error('Branch state query error:', err);
        }

        const label = cityText ? `${cityText}, ${stateText}` : stateText;
        const answer = (data.length === 0 && !error)
            ? `🔍 No branches found in "${label}". Please contact us at 0422 4354242.`
            : this.formatBranchInfo(data, error);

        const replyText = cityText || stateText;
        this._updateSession(sessionId, 'branch_query', {});
        llmService.saveToMemory(sessionId, replyText, answer);

        return {
            question: replyText,
            answer,
            context_used: {
                intent: 'branch_query', entities: { state: stateText, city: cityText || null },
                data_found: data.length, used_llm: false, is_general: false,
                from_cache: false, session_id: sessionId
            }
        };
    }

    formatClientAccount(data, error) {
        if (error) return `⚠️ Could not fetch your account details. Please try again or call 0422 4354242.`;
        if (!data || data.length === 0) {
            return `🔍 No account details found for your login. Please contact us at 0422 4354242.`;
        }

        const row = data[0];
        return `👤 Account: ${row.client_name || 'N/A'}\n` +
               `📱 Mobile: ${row.client_mobile_no || 'N/A'}\n` +
               `⭐ Subscription: ${row.subscription_tier || 'N/A'}\n` +
               `✅ Status: ${row.client_account_status || 'N/A'}`;
    }

    // Deterministic — no LLM — so buildChatbotPackagesQuery's ORDER BY sort_order
    // is shown exactly as the admin configured it, same "N. Name — ₹Price" shape
    // every other test/package listing in this chatbot already uses.
    formatChatbotPackages(data, error) {
        if (error) return `⚠️ Could not fetch available packages. Please try again or call 0422 4354242.`;
        if (!data || data.length === 0) {
            return `🔍 No packages are available right now. Please call 0422 4354242.`;
        }
        return data
            .map((d, i) => `${i + 1}. ${d.product_name} — ₹${Math.round(d.product_price)}`)
            .join('\n');
    }
}

module.exports = new LLMRetriever();
   