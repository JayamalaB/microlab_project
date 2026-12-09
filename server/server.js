const express = require('express');
const cors    = require('cors');
const path    = require('path');
const http = require('http');
const { Server } = require('socket.io');
const bookingSocket = require('./socket/bookingSocket');
const bookingController = require('./controllers/bookingController');
const settings = require('./config/settings');
const { socketAuth, guardEvents } = require('./socket/socketAuth');
require('dotenv').config();

// One failed request must not stop the server for everyone: nothing restarts
// it automatically under nohup, and running searches live in memory.
process.on('unhandledRejection', (reason) => {
  console.error('❌ [unhandledRejection]', reason);
});
process.on('uncaughtException', (err) => {
  console.error('❌ [uncaughtException]', err);
});

const app = express();
const { init: initKnowledge, reloadQA } = require('./services/knowledgeService');
const httpServer = http.createServer(app);

const io = new Server(httpServer, {
  cors: { origin: '*' },
});

// Give bookingController a reference to io so REST updates can push to sockets
bookingController.setIo(io);

io.use(socketAuth);

io.on('connection', (socket) => {
  guardEvents(socket);
  bookingSocket(io, socket);
});

// Start scheduled dispatch cron (fires every minute)
require('./scheduler/dispatchScheduler')(io);

// Marks technicians offline if no heartbeat has landed within the
// configured timeout — backstop for abrupt disconnects (see file for why
// this is separate from the 45s dispatch grace period).
require('./scheduler/technicianOfflineSweep')();

// Pushes the assigned technician a reminder 60 min before a booking and late
// alerts at +5 / +10 min while the journey hasn't started (see file).
require('./scheduler/technicianReminderScheduler')();

// Purges the 7 database log tables (server/utils/dbLogger.js) of rows older
// than 90 days — the existing .log files themselves are untouched.
require('./scheduler/logRetentionSweep')();

app.use(cors());

// Error replies never carry internal details (DB messages, SQL, error codes)
// and 5xx replies get a plain-language message — see the middleware.
app.use(require('./middleware/safeErrorResponse'));

// Razorpay webhook — must be registered BEFORE express.json() so the route
// can receive the raw Buffer needed for HMAC-SHA256 signature verification.
app.use('/api/razorpay/webhook', require('./routes/razorpayWebhook'));

// Dynamic Key Admin API — also registered BEFORE express.json(): its HMAC
// signature covers the raw request bytes, so the router must read the
// body itself (see routes/dynamicKeyAdmin.js).
app.use('/api/admin/dynamic-keys', require('./routes/dynamicKeyAdmin'));

app.use(express.json());

// Serve banner images at /banners/<filename>
app.use('/banners', express.static(path.join(__dirname, 'banners')));
app.use('/uploads', express.static(path.join(__dirname, 'uploads')));

// Routes
app.use('/api/auth',         require('./routes/auth'));
app.use('/api/chat',         require('./routes/chat'));
app.use(require('./routes/voice'));  // /transcribe  /speak  /speak-multi  /speak-stream
app.use('/api/tests',        require('./routes/tests'));
app.use('/api/bookings',     require('./routes/bookings'));
app.use('/api/technicians',  require('./routes/technicians'));
app.use('/api/branches',     require('./routes/branches'));
app.use('/api/packages',     require('./routes/packages'));
app.use('/api/patients',     require('./routes/patients'));
app.use('/api/slots',        require('./routes/slots'));
app.use('/api/upload',        require('./routes/upload'));
app.use('/api/prescriptions', require('./routes/prescriptions'));
app.use('/api/feedback',               require('./routes/feedback'));
app.use('/api/prescription-requests',  require('./routes/prescriptionRequests'));
app.use('/api/letterhead',             require('./routes/letterhead'));
app.use('/api/addresses',              require('./routes/addresses'));
app.use('/api/sliders',                require('./routes/sliders'));   // public: login / home slides
app.use('/api/app',                    require('./routes/appVersion')); // public: update check

app.get('/', (req, res) => {
  res.json({ success: true, message: 'MicroLab API running' });
});

app.get('/health', (req, res) => {
  res.json({ status: 'ok' });
});

// Hot-reload FAQ without restarting
app.post('/api/reload-qa', require('./middleware/rolloutAuth'), require('./middleware/access').requireTechnician, (req, res) => {
  const result = reloadQA();
  res.json({ success: true, ...result });
});

const PORT = process.env.PORT || 3000;

async function start() {
  await settings.init();
  await require('./services/secretCache').refreshSecret();
  await initKnowledge();
  // Rebuild in-memory dispatch state from DB before accepting connections.
  // Ensures assigned bookings from before a restart are not forgotten.
  await bookingSocket.initDispatchState();
  httpServer.listen(PORT, () => {
    console.log(`🚀 MicroLab server running on http://localhost:${PORT}`);
    console.log(`🎙️  Sarvam API key: ${process.env.SARVAM_API_KEY ? '✓ loaded' : '✗ MISSING — voice will fail'}`);
  });

  // Searches running before the restart are gone from memory. Wait for
  // technicians' apps to reconnect, then start them again.
  setTimeout(() => {
    bookingSocket.recoverPendingDispatches().catch((e) => {
      console.error('❌ [STARTUP] search recovery failed:', e.message);
    });
  }, 60_000);
}

start().catch((e) => {
  console.error('❌ [STARTUP] server failed to start:', e);
  process.exit(1);
});
