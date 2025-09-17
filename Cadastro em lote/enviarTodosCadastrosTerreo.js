#!/usr/bin/env node
/**
 * Lê planilha com colunas:
 * UserID, Name, Department, Photo, QRCode, CardNum, AccessType, ExpirationDate, OpenTimes, Timegroup, Job
 *
 * Para cada linha:
 *  - Login /api/User/Login -> token
 *  - Se Photo for URL, baixa a imagem (binário). Se vazio, envia sem Photo.
 *  - Monta PeopleJson com os valores da planilha (saneando tipos e limites).
 *  - POST /api/People/New (multipart/form-data): PeopleJson + Photo (se houver)
 *  - Coleta falhas, imprime no terminal e grava em falhas.xlsx
 */

const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const https = require('https');
const axios = require('axios');
const FormData = require('form-data');
const XLSX = require('xlsx');
const dayjs = require('dayjs');
const { v4: uuidv4 } = require('uuid');

// Limites aceitos pelo leitor (segundos Unix)
const EXP_MIN = 946659600;   // ~2000-01-01
const EXP_MAX = 4102415999;  // limite superior aceito

// ================== CONFIG ==================
const CONFIG = {
  baseURL: 'http://172.19.23.12',


  devicePassword: '0000',

  requestTimeoutMs: 60_000,
  // aceite '0' para desabilitar verificação do certificado (autoassinado)
  rejectUnauthorized: '0', // use '0' para false; qualquer outro valor -> true

  // Valores padrão caso estejam vazios na planilha
  defaults: {
    Department: '',
    QRCode: '',
    CardNum: '0',
    AccessType: 0,
    ExpirationDate: EXP_MAX,
    OpenTimes: 65535,
    Timegroup: 1,
    Job: '',
  },
};
// ============================================

if (!CONFIG.devicePassword) {
  console.error('❌ Defina a senha do dispositivo em CONFIG.devicePassword.');
  process.exit(1);
}

function toRejectUnauthorized(v) {
  // aceita boolean, string '0'/'false', etc.
  if (typeof v === 'boolean') return v;
  if (typeof v === 'string') {
    const s = v.trim().toLowerCase();
    if (s === '0' || s === 'false' || s === 'no') return false;
    return true;
  }
  return !!v;
}

function md5HexUpper(bufOrStr) {
  return crypto.createHash('md5').update(bufOrStr).digest('hex').toUpperCase();
}

async function login(axiosBase) {
  // Password salgado: MD5(Hash + senha + Hash), em HEX maiúsculo
  const Hash = uuidv4();
  const salted = Hash + CONFIG.devicePassword + Hash;
  const password = md5HexUpper(salted);

  const res = await axiosBase.post('/api/User/Login', { password, Hash }, {
    headers: { 'Content-Type': 'application/json' },
    timeout: CONFIG.requestTimeoutMs,
    validateStatus: () => true,
  });

  if (res.status !== 200 || !res.data || res.data.result !== true || !res.data.content?.token) {
    throw new Error(`Falha no login (status ${res.status}): ${JSON.stringify(res.data)}`);
  }
  return res.data.content.token;
}

function readRowsFromXlsx(inputPath) {
  const wb = XLSX.readFile(inputPath);
  const sheet = wb.Sheets[wb.SheetNames[0]];
  return XLSX.utils.sheet_to_json(sheet, { defval: '' });
}

function writeFailuresXlsx(outputPath, rows) {
  const ws = XLSX.utils.json_to_sheet(rows);
  const wb = XLSX.utils.book_new();
  XLSX.utils.book_append_sheet(wb, ws, 'falhas');
  XLSX.writeFile(wb, outputPath);
}

function coerceInt(v, fallback) {
  const n = Number(v);
  return Number.isFinite(n) ? Math.trunc(n) : fallback;
}

function sanitizeExpirationDate(v) {
  let n = Number(v);
  if (!Number.isFinite(n) || n === 0) n = CONFIG.defaults.ExpirationDate;
  if (n < EXP_MIN) n = EXP_MIN;
  if (n > EXP_MAX) n = EXP_MAX;
  return n;
}

function isHttpUrl(s) {
  return typeof s === 'string' && /^https?:\/\//i.test(s);
}

async function maybeDownloadPhoto(photoField) {
  // Retorna { buf, filename, md5, len } OU null se não tiver foto
  if (!photoField || String(photoField).trim() === '') {
    return null;
  }

  if (isHttpUrl(photoField)) {
    const res = await axios.get(photoField, {
      responseType: 'arraybuffer',
      timeout: CONFIG.requestTimeoutMs,
    });
    const buf = Buffer.from(res.data);
    const md5 = md5HexUpper(buf);
    const len = buf.length;
    // Filename a partir da URL (fallback .jpg)
    let filename = 'photo.jpg';
    try {
      const u = new URL(photoField);
      const base = path.basename(u.pathname);
      filename = base || filename;
    } catch { /* ignore */ }
    return { buf, filename, md5, len };
  }

  // Se no futuro você quiser suportar caminho local, pode adicionar aqui.
  return null;
}

function buildPeopleJsonFromRow(row, photoMeta) {
  // Campos brutos
  const UserID = String(row.UserID ?? '').trim();
  const Name = String(row.Name ?? '').trim();
  if (!UserID || !Name) {
    throw new Error('Linha inválida: "UserID" e "Name" são obrigatórios.');
  }

  const Department = String(row.Department ?? CONFIG.defaults.Department);
  const QRCode = String(row.QRCode ?? CONFIG.defaults.QRCode);
  const CardNum = String(row.CardNum ?? CONFIG.defaults.CardNum);

  const AccessType = coerceInt(row.AccessType, CONFIG.defaults.AccessType);
  const OpenTimes  = coerceInt(row.OpenTimes,  CONFIG.defaults.OpenTimes);
  const Timegroup  = coerceInt(row.Timegroup,  CONFIG.defaults.Timegroup);
  const ExpirationDate = sanitizeExpirationDate(row.ExpirationDate);

  const Job = String(row.Job ?? CONFIG.defaults.Job);

  // Montagem do PeopleJson
  const payload = {
    UserID,
    Name,
    Department,
    QRCode,
    CardNum,
    AccessType,
    ExpirationDate,
    OpenTimes,
    Timegroup,
    Job,
    // Campos aceitos mesmo vazios:
    IdentityCard: '',
    Password: '',
    Attachment: '',
    KeepOpen: 0,
    Elevators: '',
    Holidays: '',
    Fingerprints: [],
    Palmveins: [],
    FaceFeature: '',
  };

  // Se houver foto baixada, acrescenta os metadados esperados
  if (photoMeta) {
    payload.Photo = photoMeta.filename; // nome do arquivo
    payload.PhotoMD5 = photoMeta.md5;
    payload.PhotoLen = photoMeta.len;
  } else {
    // Sem foto → pode deixar Photo vazio
    payload.Photo = '';
  }

  return JSON.stringify(payload);
}

async function postPeopleNew(axiosAuthed, token, peopleJson, photoMeta) {
  const form = new FormData();
  form.append('PeopleJson', peopleJson);
  if (photoMeta && photoMeta.buf) {
    form.append('Photo', photoMeta.buf, {
      filename: photoMeta.filename,
      contentType: 'image/jpeg',
    });
  }

  const res = await axiosAuthed.post('/api/People/New', form, {
    headers: {
      ...form.getHeaders(),
      Authorization: `Bearer ${token}`,
      Accept: '*/*',
    },
    timeout: CONFIG.requestTimeoutMs,
    maxBodyLength: Infinity,
    validateStatus: () => true,
  });

  return res;
}

async function main() {
  const [,, inputPath, failuresPath] = process.argv;

  if (!inputPath || !failuresPath) {
    console.log('Uso: node send_people_http_from_sheet.js <entrada.xlsx> <falhas.xlsx>');
    process.exit(1);
  }
  if (!fs.existsSync(inputPath)) {
    console.error(`❌ Arquivo de entrada não encontrado: ${inputPath}`);
    process.exit(1);
  }

  const httpsAgent = new https.Agent({ rejectUnauthorized: toRejectUnauthorized(CONFIG.rejectUnauthorized) });

  const axiosBase = axios.create({
    baseURL: CONFIG.baseURL,
    httpsAgent,
  });

  console.log('🔐 Fazendo login...');
  const token = await login(axiosBase);

  const axiosAuthed = axios.create({
    baseURL: CONFIG.baseURL,
    httpsAgent,
  });

  const rows = readRowsFromXlsx(inputPath);
  const failures = [];
  let okCount = 0, failCount = 0, idx = 0;

  for (const row of rows) {
    idx += 1;
    const baseFail = {
      _line: idx,
      UserID: row.UserID ?? '',
      Name: row.Name ?? '',
      Photo: row.Photo ?? '',
      error: '',
      httpStatus: '',
      errCode: '',
      errMessage: '',
      raw: '',
      sent_at: dayjs().format('YYYY-MM-DD HH:mm:ss'),
    };

    try {
      const photoMeta = await maybeDownloadPhoto(row.Photo);
      const peopleJson = buildPeopleJsonFromRow(row, photoMeta);

      const res = await postPeopleNew(axiosAuthed, token, peopleJson, photoMeta);
      baseFail.httpStatus = String(res.status);

      const data = res.data;
      const ok = data && typeof data === 'object' ? data.result === true : false;

      if (!ok) {
        baseFail.errCode = (data && data.errCode != null) ? String(data.errCode) : '';
        baseFail.errMessage = (data && data.error) ? String(data.error) : 'Falha na criação';
        baseFail.raw = typeof data === 'string' ? data : JSON.stringify(data || {});
        failures.push(baseFail);
        failCount++;

        // PRINT detalhado no terminal
        console.error(
          `❌ Falha [${idx}] UserID=${baseFail.UserID} Nome="${baseFail.Name}" ` +
          `Status=${baseFail.httpStatus} ErrCode=${baseFail.errCode} ` +
          `Mensagem="${baseFail.errMessage}"`
        );
      } else {
        okCount++;
      }

    } catch (e) {
      baseFail.error = e?.message || 'Erro inesperado';
      failures.push(baseFail);
      failCount++;

      // PRINT de exceção no terminal
      console.error(
        `❌ Falha [${idx}] UserID=${baseFail.UserID} Nome="${baseFail.Name}" ` +
        `Erro="${baseFail.error}"`
      );
    }

    process.stdout.write(`\rEnviados: ${okCount + failCount} | OK: ${okCount} | Falhas: ${failCount}`);
  }

  console.log('\n📄 Gravando planilha de falhas...');
  writeFailuresXlsx(failuresPath, failures);
  console.log(`✅ Fim. Sucesso: ${okCount} | Falhas: ${failCount} | Planilha de falhas: ${failuresPath}`);
}

main().catch(err => {
  console.error('\n❌ Erro fatal:', err);
  process.exit(1);
});
