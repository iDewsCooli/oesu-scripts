/**
 * =======================================================================
 *  OESU Vault: Drive Ransomware Watch
 *  Version 1.0  (2026-11-30)
 *
 *  The OESU equivalent of Rubrik's "Anomaly Detection" for Google Drive.
 *  Every 15 minutes it reads the Google Workspace Drive audit log for the
 *  last hour and flags any account (staff or student) whose activity looks
 *  like ransomware or mass theft:
 *
 *    - mass edits or uploads        (encrypting files in place, or a synced
 *                                    PC pushing encrypted copies up)
 *    - mass renames                 (ransomware often renames every file)
 *    - mass trash or delete
 *    - mass downloads               (data theft before encryption)
 *    - any file named like a ransom note or with a ransomware extension
 *
 *  READ ONLY. It never changes, suspends or signs out a user. It writes one
 *  row per alert to the "Alerts" tab of the status Sheet and emails the
 *  alert address. Containment stays a human decision.
 *
 *  SETUP (one time, about 10 minutes)
 *   1. Sign in as a super admin (or an account with the Reports admin
 *      privilege). Go to script.google.com and create a new project named
 *      "OESU Drive Ransomware Watch". Paste this file in.
 *   2. Services (+) > add "Admin SDK API" (identifier AdminReports).
 *   3. Project Settings > Script properties:
 *        SHEET_ID   id of the "OESU Backup Status" Google Sheet
 *        ALERT_TO   helpdesk@oesu.org,jeff.jamele@oesu.org
 *      Optional threshold overrides (per user, per 60 minute window):
 *        MAX_EDITS 400   MAX_RENAMES 60   MAX_DELETES 150   MAX_DOWNLOADS 400
 *   4. Run selfTest() once and approve the permissions. It prints the
 *      busiest accounts of the last hour and makes no alert.
 *   5. Run installTrigger() once. It schedules checkDrive() every 15 min.
 *
 *  TUNING
 *   Google's audit log usually arrives within minutes but can lag an hour
 *   or more, so this is an early warning, not an instant one. Run selfTest()
 *   during a busy school day and set thresholds above normal peaks (a
 *   teacher copying a Classroom template to 100 students is normal).
 *   Accounts listed in IGNORE_ACTORS (comma separated script property) are
 *   skipped, for example a migration service account during the S: drive
 *   move.
 * =======================================================================
 */

var WINDOW_MINUTES = 60;
var REALERT_MINUTES = 120;

var EVENT_GROUPS = {
  edits:     ['edit', 'upload'],
  renames:   ['rename'],
  deletes:   ['trash', 'delete'],
  downloads: ['download']
};

var DEFAULT_LIMITS = { edits: 400, renames: 60, deletes: 150, downloads: 400 };

// Ransom note names and extensions seen in common K-12 ransomware families.
var SUSPICIOUS_NAME = new RegExp(
  '(readme.*(decrypt|restore|recover)|how[_ -]?to[_ -]?(decrypt|restore|recover)|' +
  'restore[_ -]?my[_ -]?files|decrypt[_ -]?(instructions|files)|_readme\\.txt$|' +
  '\\.(locked|encrypted|enc|crypt|crypted|cry|lockbit|phobos|dharma|akira|' +
  'blackcat|basta|royal|rhysida|medusa|play|8base|hive|ryuk|conti|wncry|' +
  'wnry|cerber|locky)$)', 'i');

function props_() { return PropertiesService.getScriptProperties(); }

function limits_() {
  var p = props_();
  return {
    edits:     Number(p.getProperty('MAX_EDITS'))     || DEFAULT_LIMITS.edits,
    renames:   Number(p.getProperty('MAX_RENAMES'))   || DEFAULT_LIMITS.renames,
    deletes:   Number(p.getProperty('MAX_DELETES'))   || DEFAULT_LIMITS.deletes,
    downloads: Number(p.getProperty('MAX_DOWNLOADS')) || DEFAULT_LIMITS.downloads
  };
}

function ignored_() {
  var raw = props_().getProperty('IGNORE_ACTORS') || '';
  return raw.split(',').map(function (s) { return s.trim().toLowerCase(); }).filter(String);
}

/** Pull every Drive audit event of one name in the window. */
function fetchEvents_(eventName, startIso) {
  var out = [];
  var pageToken;
  do {
    var resp = AdminReports.Activities.list('all', 'drive', {
      eventName: eventName,
      startTime: startIso,
      maxResults: 1000,
      pageToken: pageToken
    });
    (resp.items || []).forEach(function (a) { out.push(a); });
    pageToken = resp.nextPageToken;
  } while (pageToken);
  return out;
}

function paramValues_(event) {
  var vals = [];
  (event.parameters || []).forEach(function (p) {
    if (['doc_title', 'new_value', 'old_value'].indexOf(p.name) === -1) return;
    if (p.value) vals.push(p.value);
    (p.multiValue || []).forEach(function (v) { vals.push(v); });
  });
  return vals;
}

/** Count activity per actor for the last WINDOW_MINUTES. */
function tally_() {
  var start = new Date(Date.now() - WINDOW_MINUTES * 60 * 1000).toISOString();
  var skip = ignored_();
  var byUser = {};

  Object.keys(EVENT_GROUPS).forEach(function (group) {
    EVENT_GROUPS[group].forEach(function (eventName) {
      fetchEvents_(eventName, start).forEach(function (a) {
        var who = ((a.actor && a.actor.email) || 'unknown').toLowerCase();
        if (skip.indexOf(who) !== -1) return;
        var u = byUser[who] || (byUser[who] = { edits: 0, renames: 0, deletes: 0, downloads: 0, suspicious: [] });
        (a.events || []).forEach(function (e) {
          if (e.name !== eventName) return;
          u[group]++;
          paramValues_(e).forEach(function (v) {
            if (SUSPICIOUS_NAME.test(v) && u.suspicious.length < 10) u.suspicious.push(v);
          });
        });
      });
    });
  });
  return byUser;
}

/** Main job, run by the trigger. */
function checkDrive() {
  var lim = limits_();
  var byUser = tally_();
  var p = props_();
  var now = Date.now();
  var alerts = [];

  Object.keys(byUser).forEach(function (who) {
    var u = byUser[who];
    var reasons = [];
    Object.keys(lim).forEach(function (k) {
      if (u[k] > lim[k]) reasons.push(k + ' ' + u[k] + ' (limit ' + lim[k] + ')');
    });
    if (u.suspicious.length) reasons.push('ransomware-style file names: ' + u.suspicious.join(' ; '));
    if (!reasons.length) return;

    var key = 'lastAlert:' + who;
    var last = Number(p.getProperty(key)) || 0;
    if (now - last < REALERT_MINUTES * 60 * 1000) return;
    p.setProperty(key, String(now));
    alerts.push({ who: who, u: u, reasons: reasons });
  });

  if (!alerts.length) { log_('ok', 'no anomalies in last ' + WINDOW_MINUTES + ' min'); return; }
  alerts.forEach(function (al) { record_(al); });
  notify_(alerts);
}

function record_(al) {
  var id = props_().getProperty('SHEET_ID');
  if (!id) return;
  var ss = SpreadsheetApp.openById(id);
  var sh = ss.getSheetByName('Alerts') || ss.insertSheet('Alerts');
  if (sh.getLastRow() === 0) {
    sh.appendRow(['Detected', 'Account', 'Edits+uploads', 'Renames', 'Trash+delete', 'Downloads', 'Why', 'Handled by', 'Outcome']);
  }
  sh.appendRow([new Date(), al.who, al.u.edits, al.u.renames, al.u.deletes, al.u.downloads, al.reasons.join(' | '), '', '']);
}

function notify_(alerts) {
  var to = props_().getProperty('ALERT_TO');
  if (!to) return;
  var lines = alerts.map(function (al) { return '- ' + al.who + ': ' + al.reasons.join('; '); });
  MailApp.sendEmail({
    to: to,
    subject: 'OESU Vault: possible ransomware or mass data activity in Google Drive (' + alerts.length + ' account' + (alerts.length > 1 ? 's' : '') + ')',
    body:
      'Drive Ransomware Watch flagged the accounts below in the last ' + WINDOW_MINUTES + ' minutes.\n\n' +
      lines.join('\n') + '\n\n' +
      'What to do now:\n' +
      '1. Look at the account in Admin console > Reporting > Audit and investigation > Drive log events.\n' +
      '2. If it is not a known bulk job, reset the password, sign the user out of all sessions and ' +
      'pause Drive for desktop on their computer (unplug it from the network if files are being encrypted).\n' +
      '3. Record what you did in the Alerts tab of the OESU Backup Status sheet.\n' +
      '4. Restore affected files from the OESU Vault backup to a point before the first flagged time.\n'
  });
}

function log_(status, msg) {
  var id = props_().getProperty('SHEET_ID');
  if (!id) return;
  var ss = SpreadsheetApp.openById(id);
  var sh = ss.getSheetByName('Watch log') || ss.insertSheet('Watch log');
  if (sh.getLastRow() === 0) sh.appendRow(['Run', 'Status', 'Detail']);
  sh.appendRow([new Date(), status, msg]);
  if (sh.getLastRow() > 3000) sh.deleteRows(2, 1000);
}

/** Dry run: print the 15 busiest accounts of the last hour. No alerts. */
function selfTest() {
  var byUser = tally_();
  var rows = Object.keys(byUser).map(function (w) {
    var u = byUser[w];
    return [w, u.edits, u.renames, u.deletes, u.downloads, u.suspicious.length];
  });
  rows.sort(function (a, b) { return (b[1] + b[2] + b[3] + b[4]) - (a[1] + a[2] + a[3] + a[4]); });
  Logger.log('account | edits+uploads | renames | trash+delete | downloads | suspicious names');
  rows.slice(0, 15).forEach(function (r) { Logger.log(r.join(' | ')); });
  Logger.log('Limits in force: ' + JSON.stringify(limits_()));
}

function installTrigger() {
  ScriptApp.getProjectTriggers().forEach(function (t) {
    if (t.getHandlerFunction() === 'checkDrive') ScriptApp.deleteTrigger(t);
  });
  ScriptApp.newTrigger('checkDrive').timeBased().everyMinutes(15).create();
  Logger.log('checkDrive scheduled every 15 minutes.');
}
