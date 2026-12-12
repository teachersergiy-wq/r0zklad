/**
 * RZ-007 — encrypted full backup of r0zklad-dev to a private Google Drive folder.
 *
 * Required Script Properties (Project Settings → Script Properties):
 *   SUPABASE_URL
 *   SUPABASE_ANON_KEY
 *   BACKUP_AUTH_EMAIL
 *   BACKUP_AUTH_PASSWORD
 *   BACKUP_ENCRYPTION_KEY       (at least 32 characters; keep a separate offline copy)
 *   BACKUP_FOLDER_ID
 *   BACKUP_LOG_SPREADSHEET_ID
 *   BACKUP_ALERT_EMAIL
 *
 * Only the dedicated backup Auth account should be used here.
 * Never log or email passwords, passphrases, access tokens or backup payloads.
 */

const RZ_BACKUP_DAILY_PREFIX = 'r0zklad-backup-daily-';
const RZ_BACKUP_MONTHLY_PREFIX = 'r0zklad-backup-monthly-';
const RZ_BACKUP_DAILY_KEEP = 30;
const RZ_BACKUP_MONTHLY_KEEP = 12;
const RZ_BACKUP_TIMEZONE = 'Europe/Kyiv';
const RZ_BACKUP_TRIGGER_HOUR = 3;
const RZ_BACKUP_TRIGGER_MINUTE = 15;

function runFullBackup() {
  let cfg;
  try {
    cfg = getBackupConfig_();

    const accessToken = authenticateBackupUser_(cfg);
    const result = requestEncryptedBackup_(cfg, accessToken);
    validateBackupResponse_(result);

    const ciphertextBytes = Utilities.base64Decode(result.payload_base64);
    const ciphertextSha256 = sha256Hex_(ciphertextBytes);

    const envelope = {
      format: result.format,
      format_version: result.format_version,
      algorithm: result.algorithm,
      exported_at_utc: result.manifest.exported_at_utc,
      payload_sha256: result.payload_sha256,
      ciphertext_sha256: ciphertextSha256,
      payload_base64: result.payload_base64
    };

    const jsonText = JSON.stringify(envelope);
    const dailyName = RZ_BACKUP_DAILY_PREFIX + dateKey_(new Date()) + '.json';
    const folder = DriveApp.getFolderById(cfg.folderId);

    createOrReplaceFile_(folder, dailyName, jsonText);
    let monthlyName = '';

    // Keep one monthly recovery point, taken on the first daily run of each month.
    if (new Date().getDate() === 1) {
      monthlyName = RZ_BACKUP_MONTHLY_PREFIX + monthKey_(new Date()) + '.json';
      createOrReplaceFile_(folder, monthlyName, jsonText);
    }

    pruneBackups_(folder);

    const manifestTables = result.manifest.tables || {};
    const tableNames = Object.keys(manifestTables).sort();
    const totalRows = Number(result.manifest.total_rows || 0);

    appendSuccessLog_(
      cfg,
      new Date(),
      dailyName,
      monthlyName,
      Utilities.newBlob(jsonText).getBytes().length,
      tableNames.length,
      totalRows,
      result.payload_sha256,
      ciphertextSha256
    );
    appendTableCounts_(cfg, new Date(), manifestTables);

    return {
      status: 'OK',
      daily_file: dailyName,
      monthly_file: monthlyName,
      table_count: tableNames.length,
      total_rows: totalRows
    };
  } catch (error) {
    const message = safeErrorMessage_(error);
    try {
      if (cfg) appendFailureLog_(cfg, new Date(), message);
    } catch (logError) {
      // Do not replace the original backup error with a secondary logging error.
    }
    try {
      if (cfg && cfg.alertEmail) {
        MailApp.sendEmail({
          to: cfg.alertEmail,
          subject: '[r0zklad] Помилка резервного копіювання',
          body: 'Щоденне резервне копіювання не виконано.\n\n' +
            'Час: ' + new Date().toISOString() + '\n' +
            'Помилка: ' + message + '\n\n' +
            'Секрети та вміст бази даних у лист не додаються.'
        });
      }
    } catch (mailError) {
      // Mail delivery failure must not expose any backup credentials.
    }
    throw new Error('Резервне копіювання не виконано: ' + message);
  }
}

/**
 * Verifies the newest daily backup by decrypting it inside r0zklad-dev.
 * The database returns validation metadata only; plaintext is never sent to Apps Script.
 */
function verifyLatestBackup() {
  const cfg = getBackupConfig_();
  const accessToken = authenticateBackupUser_(cfg);
  const folder = DriveApp.getFolderById(cfg.folderId);
  const iterator = folder.getFiles();
  const candidates = [];

  while (iterator.hasNext()) {
    const file = iterator.next();
    if (/^r0zklad-backup-daily-\\d{4}-\\d{2}-\\d{2}\\.json$/.test(file.getName())) {
      candidates.push(file);
    }
  }

  if (candidates.length === 0) {
    throw new Error('У папці не знайдено щоденної резервної копії.');
  }

  candidates.sort(function(a, b) {
    return b.getName().localeCompare(a.getName());
  });

  const file = candidates[0];
  let envelope;
  try {
    envelope = JSON.parse(file.getBlob().getDataAsString('UTF-8'));
  } catch (error) {
    throw new Error('Файл резервної копії не є коректним JSON-конвертом.');
  }

  if (!envelope ||
      envelope.format !== 'r0zklad-encrypted-backup' ||
      envelope.format_version !== 1 ||
      !envelope.payload_base64 ||
      !/^[0-9a-f]{64}$/i.test(envelope.payload_sha256 || '') ||
      !/^[0-9a-f]{64}$/i.test(envelope.ciphertext_sha256 || '')) {
    throw new Error('Формат зашифрованої резервної копії неочікуваний.');
  }

  const cipherBytes = Utilities.base64Decode(envelope.payload_base64);
  const actualCipherHash = sha256Hex_(cipherBytes);
  if (actualCipherHash !== envelope.ciphertext_sha256) {
    throw new Error('SHA-256 шифротексту не збігається з файлом.');
  }

  const result = requestBackupVerification_(cfg, accessToken, envelope);
  if (!result || result.valid !== true) {
    const reason = result && result.reason ? result.reason : 'unknown';
    throw new Error('Перевірка резервної копії не пройдена: ' + reason);
  }

  appendVerificationLog_(cfg, new Date(), file.getName(), result);
  return {
    status: 'VERIFIED',
    file: file.getName(),
    table_count: Number(result.table_count || 0),
    total_rows: Number(result.total_rows || 0),
    payload_sha256: result.payload_sha256,
    table_hashes_verified: result.table_hashes_verified === true
  };
}

function requestBackupVerification_(cfg, accessToken, envelope) {
  return fetchJson_(
    cfg.supabaseUrl + '/rest/v1/rpc/v2_verify_full_backup',
    {
      method: 'post',
      contentType: 'application/json',
      headers: {
        apikey: cfg.anonKey,
        Authorization: 'Bearer ' + accessToken
      },
      payload: JSON.stringify({
        p_payload_base64: envelope.payload_base64,
        p_expected_sha256: envelope.payload_sha256,
        p_passphrase: cfg.encryptionKey
      })
    },
    'Не вдалося перевірити зашифрований backup'
  );
}

function appendVerificationLog_(cfg, when, fileName, result) {
  const sheet = getOrCreateSheet_(cfg, 'Backup_Verification', [
    'Час UTC', 'Статус', 'Файл', 'Таблиць', 'Рядків загалом',
    'SHA-256 payload', 'Контрольні суми таблиць'
  ]);
  sheet.appendRow([
    when.toISOString(),
    'VERIFIED',
    fileName,
    Number(result.table_count || 0),
    Number(result.total_rows || 0),
    result.payload_sha256 || '',
    result.table_hashes_verified === true ? 'OK' : 'FAILED'
  ]);
}

function installDailyBackupTrigger() {
  ScriptApp.getProjectTriggers()
    .filter(function(trigger) {
      return trigger.getHandlerFunction() === 'runFullBackup';
    })
    .forEach(function(trigger) {
      ScriptApp.deleteTrigger(trigger);
    });

  ScriptApp.newTrigger('runFullBackup')
    .timeBased()
    .everyDays(1)
    .atHour(RZ_BACKUP_TRIGGER_HOUR)
    .nearMinute(RZ_BACKUP_TRIGGER_MINUTE)
    .inTimezone(RZ_BACKUP_TIMEZONE)
    .create();
}

function getBackupConfig_() {
  const props = PropertiesService.getScriptProperties();
  const cfg = {
    supabaseUrl: (props.getProperty('SUPABASE_URL') || '').replace(/\/+$/, ''),
    anonKey: props.getProperty('SUPABASE_ANON_KEY') || '',
    email: props.getProperty('BACKUP_AUTH_EMAIL') || '',
    password: props.getProperty('BACKUP_AUTH_PASSWORD') || '',
    encryptionKey: props.getProperty('BACKUP_ENCRYPTION_KEY') || '',
    folderId: props.getProperty('BACKUP_FOLDER_ID') || '',
    spreadsheetId: props.getProperty('BACKUP_LOG_SPREADSHEET_ID') || '',
    alertEmail: props.getProperty('BACKUP_ALERT_EMAIL') || ''
  };

  Object.keys(cfg).forEach(function(key) {
    if (!cfg[key]) throw new Error('Не задано Script Property: ' + key);
  });
  if (cfg.encryptionKey.length < 32) {
    throw new Error('BACKUP_ENCRYPTION_KEY має містити щонайменше 32 символи.');
  }
  return cfg;
}

function authenticateBackupUser_(cfg) {
  const response = fetchJson_(
    cfg.supabaseUrl + '/auth/v1/token?grant_type=password',
    {
      method: 'post',
      contentType: 'application/json',
      headers: { apikey: cfg.anonKey },
      payload: JSON.stringify({
        email: cfg.email,
        password: cfg.password
      })
    },
    'Не вдалося автентифікувати backup-користувача'
  );

  if (!response.access_token) {
    throw new Error('Supabase Auth не повернув access token.');
  }
  return response.access_token;
}

function requestEncryptedBackup_(cfg, accessToken) {
  return fetchJson_(
    cfg.supabaseUrl + '/rest/v1/rpc/v2_export_full_backup',
    {
      method: 'post',
      contentType: 'application/json',
      headers: {
        apikey: cfg.anonKey,
        Authorization: 'Bearer ' + accessToken
      },
      payload: JSON.stringify({
        p_passphrase: cfg.encryptionKey
      })
    },
    'Не вдалося отримати зашифрований backup'
  );
}

function fetchJson_(url, options, errorPrefix) {
  const response = UrlFetchApp.fetch(
    url,
    Object.assign({ muteHttpExceptions: true }, options)
  );
  const status = response.getResponseCode();
  if (status < 200 || status >= 300) {
    // Do not include response body: it may contain sensitive server details.
    throw new Error(errorPrefix + ' (HTTP ' + status + ').');
  }
  try {
    return JSON.parse(response.getContentText());
  } catch (error) {
    throw new Error(errorPrefix + ': сервер повернув некоректний JSON.');
  }
}

function validateBackupResponse_(result) {
  if (!result ||
      result.format !== 'r0zklad-encrypted-backup' ||
      result.format_version !== 1 ||
      !result.payload_base64 ||
      !/^[0-9a-f]{64}$/i.test(result.payload_sha256 || '') ||
      !result.manifest ||
      !result.manifest.tables) {
    throw new Error('Сервер повернув backup неочікуваного формату.');
  }
}

function createOrReplaceFile_(folder, fileName, content) {
  const newFile = folder.createFile(
    Utilities.newBlob(content, 'application/json', fileName)
  );

  const matches = folder.getFilesByName(fileName);
  while (matches.hasNext()) {
    const oldFile = matches.next();
    if (oldFile.getId() !== newFile.getId()) oldFile.setTrashed(true);
  }
  return newFile;
}

function pruneBackups_(folder) {
  pruneByPrefix_(folder, RZ_BACKUP_DAILY_KEEP,
    /^r0zklad-backup-daily-(\d{4}-\d{2}-\d{2})\.json$/);
  pruneByPrefix_(folder, RZ_BACKUP_MONTHLY_KEEP,
    /^r0zklad-backup-monthly-(\d{4}-\d{2})\.json$/);
}

function pruneByPrefix_(folder, keepCount, pattern) {
  const files = folder.getFiles();
  const matches = [];
  while (files.hasNext()) {
    const file = files.next();
    const match = file.getName().match(pattern);
    if (match) matches.push({ file: file, key: match[1] });
  }
  matches.sort(function(a, b) {
    return b.key.localeCompare(a.key);
  });
  matches.slice(keepCount).forEach(function(item) {
    item.file.setTrashed(true);
  });
}

function appendSuccessLog_(cfg, when, dailyName, monthlyName, bytes, tableCount,
                           totalRows, payloadHash, ciphertextHash) {
  const sheet = getOrCreateSheet_(cfg, 'Backup_Log', [
    'Час UTC', 'Статус', 'Щоденний файл', 'Місячний файл',
    'Розмір JSON, байт', 'Таблиць', 'Рядків загалом',
    'SHA-256 payload', 'SHA-256 ciphertext', 'Помилка'
  ]);
  sheet.appendRow([
    when.toISOString(), 'OK', dailyName, monthlyName, bytes,
    tableCount, totalRows, payloadHash, ciphertextHash, ''
  ]);
}

function appendFailureLog_(cfg, when, message) {
  const sheet = getOrCreateSheet_(cfg, 'Backup_Log', [
    'Час UTC', 'Статус', 'Щоденний файл', 'Місячний файл',
    'Розмір JSON, байт', 'Таблиць', 'Рядків загалом',
    'SHA-256 payload', 'SHA-256 ciphertext', 'Помилка'
  ]);
  sheet.appendRow([when.toISOString(), 'ERROR', '', '', '', '', '', '', '', message]);
}

function appendTableCounts_(cfg, when, tableManifest) {
  const sheet = getOrCreateSheet_(cfg, 'Backup_Table_Counts', [
    'Час UTC', 'Таблиця', 'Кількість рядків', 'SHA-256 таблиці'
  ]);
  Object.keys(tableManifest).sort().forEach(function(tableName) {
    const entry = tableManifest[tableName];
    sheet.appendRow([
      when.toISOString(),
      tableName,
      Number(entry.row_count || 0),
      entry.sha256 || ''
    ]);
  });
}

function getOrCreateSheet_(cfg, name, headers) {
  const spreadsheet = SpreadsheetApp.openById(cfg.spreadsheetId);
  let sheet = spreadsheet.getSheetByName(name);
  if (!sheet) sheet = spreadsheet.insertSheet(name);
  if (sheet.getLastRow() === 0) {
    sheet.getRange(1, 1, 1, headers.length).setValues([headers]);
    sheet.setFrozenRows(1);
  }
  return sheet;
}

function sha256Hex_(bytes) {
  return Utilities.computeDigest(Utilities.DigestAlgorithm.SHA_256, bytes)
    .map(function(value) {
      return ('0' + (value & 0xff).toString(16)).slice(-2);
    })
    .join('');
}

function dateKey_(date) {
  return Utilities.formatDate(date, RZ_BACKUP_TIMEZONE, 'yyyy-MM-dd');
}

function monthKey_(date) {
  return Utilities.formatDate(date, RZ_BACKUP_TIMEZONE, 'yyyy-MM');
}

function safeErrorMessage_(error) {
  const message = String(error && error.message ? error.message : error);
  return message.slice(0, 500);
}
