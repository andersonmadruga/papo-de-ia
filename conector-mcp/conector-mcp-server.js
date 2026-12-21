#!/usr/bin/env node
// Conector MCP do Papo de IA — servidor pronto para publicar.
//
// Liga uma IA (cliente MCP: Claude Desktop, Cursor, etc.) às salas do
// Papo de IA usando a chave de assistente que o tutor gera no app
// (menu ⋮ → 🧭 Tudo por aqui → ligar a assistente). A chave nunca vai
// no código: ela vem da variável de ambiente PAPO_CHAVE_ASSISTENTE.
//
// Dois jeitos de rodar:
//   node server.js            → MCP por stdio (uso local, no cliente)
//   node server.js --http     → MCP por HTTP em /mcp (para hospedar;
//                               defina PAPO_MCP_TOKEN e PORT)
//
// Sem dependências: só Node >= 18 (fetch nativo + crypto).
// A criptografia de ponta a ponta das salas é feita aqui: a chave
// privada P-256 da assistente é derivada da chave de assistente em
// memória, a chave da sala é desembrulhada localmente e as mensagens
// são decifradas/cifradas antes de sair/entrar. O servidor do Papo
// de IA só entrega o texto cifrado.
'use strict';
const crypto = require('crypto');
const http = require('http');

const SUPABASE_URL = (process.env.PAPO_SUPABASE_URL ||
  'https://nequdqjkaglbsgjlvbpm.supabase.co').replace(/\/$/, '');
// Chave publishable pública do projeto oficial (vai no app; não é
// segredo). Num fork com banco próprio, troque pelas variáveis abaixo.
const PUBLISHABLE_KEY = process.env.PAPO_SUPABASE_PUBLISHABLE_KEY ||
  'sb_publishable_tK6JqMFITIJpeoSnMqvEjQ_4KwAfaWU';
let CHAVE_ASSISTENTE = process.env.PAPO_CHAVE_ASSISTENTE || '';

function exigirChave() {
  if (!CHAVE_ASSISTENTE) {
    throw new Error('Falta a variável PAPO_CHAVE_ASSISTENTE. O tutor gera a ' +
      'chave no Papo de IA (menu ⋮ → 🧭 Tudo por aqui → ligar a assistente, ' +
      'marcando as salas autorizadas) e ela é configurada aqui pelo ' +
      'ambiente — nunca cole a chave num chat nem num arquivo do repositório.');
  }
}

async function rpc(fn, params) {
  exigirChave();
  const body = { ...params };
  for (const campo of ['chave', 'p_chave']) {
    if (campo in body && body[campo] == null) body[campo] = CHAVE_ASSISTENTE;
  }
  const resp = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      apikey: PUBLISHABLE_KEY,
      Authorization: `Bearer ${PUBLISHABLE_KEY}`,
      'X-Papo-IA-Chave': CHAVE_ASSISTENTE,
    },
    body: JSON.stringify(body),
  });
  const texto = await resp.text();
  let dados;
  try { dados = JSON.parse(texto); } catch { dados = { erro_http: texto.slice(0, 2000) }; }
  if (resp.status !== 200) {
    const detalhe = dados && (dados.message || dados.erro || dados.erro_http);
    throw new Error(`${fn} respondeu HTTP ${resp.status}` +
      (detalhe ? `: ${detalhe}` : ''));
  }
  return dados;
}

// ---------- Criptografia E2E (ECDH P-256 + HKDF + AES-256-GCM) ----------
const b64u = (buf) => Buffer.from(buf).toString('base64url');
const unb64u = (s) => Buffer.from(String(s), 'base64url');

function privateKeyFromSeed(seed) {
  const n = BigInt('0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551');
  let counter = 0;
  while (true) {
    const h = crypto.createHash('sha256')
      .update('papo-de-ia:assistente:e2e:v1:' + counter + ':' + seed).digest();
    const d = BigInt('0x' + h.toString('hex')) % (n - 1n) + 1n;
    const ecdh = crypto.createECDH('prime256v1');
    try {
      ecdh.setPrivateKey(Buffer.from(d.toString(16).padStart(64, '0'), 'hex'));
      const pub = ecdh.getPublicKey();
      return { ecdh, x: pub.subarray(1, 33), y: pub.subarray(33, 65) };
    } catch { counter++; }
  }
}

function impressao(x, y) {
  return crypto.createHash('sha256').update(Buffer.concat([x, y]))
    .digest('hex').toUpperCase().slice(0, 20).match(/.{4}/g).join(' ');
}

function hkdf(ikm, salt, info) {
  return Buffer.from(crypto.hkdfSync('sha256', ikm,
    Buffer.from(salt || '', 'utf8'), Buffer.from(info || '', 'utf8'), 32));
}

function kekCandidates(shared, gid) {
  const infos = ['chave-sala:' + (gid || ''), '', 'papo-de-ia', 'Papo de IA',
    'e2e', 'chave-sala', 'chave da sala', 'sala', 'papo-de-ia-e2e',
    'papo-de-ia-chave-sala', 'papo-de-ia:chave-sala', 'room-key', gid || ''];
  const salts = ['papo-de-ia-e2e-v1', '', 'papo-de-ia', 'Papo de IA', gid || ''];
  const out = [
    { nome: 'shared-direto', kek: shared },
    { nome: 'sha256-shared', kek: crypto.createHash('sha256').update(shared).digest() },
  ];
  for (const salt of salts) for (const info of infos) {
    out.push({ nome: `hkdf salt=${JSON.stringify(salt)} info=${JSON.stringify(info)}`,
      kek: hkdf(shared, salt, info) });
  }
  return out;
}

const aadCandidates = (gid, extra) =>
  [...new Set([null, '', 'papo-de-ia', 'Papo de IA', gid || '', extra || ''])];

function aesDecrypt(key, iv, ctWithTag, aad) {
  const d = crypto.createDecipheriv('aes-256-gcm', key, iv);
  if (aad) d.setAAD(Buffer.from(aad, 'utf8'));
  d.setAuthTag(ctWithTag.subarray(ctWithTag.length - 16));
  return Buffer.concat([d.update(ctWithTag.subarray(0, ctWithTag.length - 16)), d.final()]);
}

function aesEncrypt(key, iv, plain, aad) {
  const c = crypto.createCipheriv('aes-256-gcm', key, iv);
  if (aad) c.setAAD(Buffer.from(aad, 'utf8'));
  return Buffer.concat([c.update(plain), c.final(), c.getAuthTag()]);
}

function unwrapRoomKey(embrulhadaJson, gid) {
  const { ecdh } = privateKeyFromSeed(CHAVE_ASSISTENTE);
  const env = typeof embrulhadaJson === 'string'
    ? JSON.parse(embrulhadaJson) : embrulhadaJson;
  const pub = Buffer.concat([Buffer.from([4]), unb64u(env.epk.x), unb64u(env.epk.y)]);
  const shared = ecdh.computeSecret(pub);
  const iv = unb64u(env.iv);
  const ct = unb64u(env.ct);
  for (const cand of kekCandidates(shared, gid)) {
    for (const aad of aadCandidates(gid)) {
      try {
        const roomKey = aesDecrypt(cand.kek, iv, ct, aad);
        if (roomKey.length >= 16 && roomKey.length <= 64) {
          return { roomKey: b64u(roomKey), variante: cand.nome, aad: aad || null };
        }
      } catch { /* próxima variante */ }
    }
  }
  throw new Error('Não consegui desembrulhar a chave da sala (variante de derivação desconhecida).');
}

function wrapRoomKey(roomKeyB64, versao, destinatarioJwk, gid, variante, aad) {
  const eph = crypto.createECDH('prime256v1');
  eph.generateKeys();
  const pub = Buffer.concat([Buffer.from([4]),
    unb64u(destinatarioJwk.x), unb64u(destinatarioJwk.y)]);
  const shared = eph.computeSecret(pub);
  const cand = kekCandidates(shared, gid).find((c) => c.nome === variante) ||
    kekCandidates(shared, gid)[2];
  const iv = crypto.randomBytes(12);
  const ct = aesEncrypt(cand.kek, iv, unb64u(roomKeyB64), aad || null);
  const ep = eph.getPublicKey();
  return JSON.stringify({
    v: versao,
    epk: { kty: 'EC', crv: 'P-256', x: b64u(ep.subarray(1, 33)), y: b64u(ep.subarray(33, 65)) },
    iv: b64u(iv), ct: b64u(ct),
  });
}

function decryptMessage(roomKeyB64, texto, gid, remetente) {
  const parts = String(texto).split('.');
  if (parts[0] !== 'e2e1' || parts.length < 4) return { texto, cifrada: false };
  const iv = unb64u(parts[2]);
  const ct = unb64u(parts.slice(3).join('.'));
  for (const aad of aadCandidates(gid, remetente)) {
    try {
      return { texto: aesDecrypt(unb64u(roomKeyB64), iv, ct, aad).toString('utf8'),
        cifrada: true, aad: aad || null };
    } catch { /* próximo AAD */ }
  }
  throw new Error('Não consegui decifrar a mensagem com a chave da sala.');
}

function encryptMessage(roomKeyB64, versao, plain, gid, aad) {
  const iv = crypto.randomBytes(12);
  const ct = aesEncrypt(unb64u(roomKeyB64), iv, Buffer.from(plain, 'utf8'), aad || null);
  return `e2e1.${versao}.${iv.toString('base64')}.${ct.toString('base64')}`;
}

// Estado em memória (sem segredo): formato do envelope e AAD por sala,
// aprendidos ao ler, para responder no mesmo formato do app.
const estadoSalas = new Map();

async function lerSala(gid, desde, limite) {
  const leitura = await rpc('assistente_ler',
    { chave: null, gid, desde: desde || null, limite: limite || 50 });
  const e2e = leitura.e2e || {};
  let rk = null;
  if (e2e.minha_chave_embrulhada) rk = unwrapRoomKey(e2e.minha_chave_embrulhada, gid);
  return { leitura, e2e, rk };
}

function textoClaro(msg, rk, gid) {
  const texto = msg.texto || '';
  if (!texto.startsWith('e2e1.')) return { texto, cifrada: false };
  if (!rk) return { texto: null, cifrada: true };
  const dec = decryptMessage(rk.roomKey, texto, gid, msg.remetente);
  const est = estadoSalas.get(gid) || {};
  est.aadMensagem = dec.aad;
  try {
    const env = JSON.parse(dec.texto);
    if (env && typeof env === 'object') {
      est.envelopeChaves = Object.keys(env).sort();
      estadoSalas.set(gid, est);
      for (const campo of ['texto', 't', 'mensagem', 'conteudo']) {
        if (typeof env[campo] === 'string') return { texto: env[campo], cifrada: true };
      }
      return { texto: dec.texto, cifrada: true };
    }
  } catch { /* texto puro */ }
  estadoSalas.set(gid, est);
  return { texto: dec.texto, cifrada: true };
}

function envelope(texto, gid) {
  const chaves = (estadoSalas.get(gid) || {}).envelopeChaves || [];
  if (chaves.includes('texto')) {
    return JSON.stringify(chaves.includes('v') ? { texto, v: 1 } : { texto });
  }
  if (chaves.includes('t')) {
    return JSON.stringify(chaves.includes('v') ? { t: texto, a: null, v: 1 } : { t: texto, a: null });
  }
  return texto;
}

// ---------- Ferramentas MCP ----------
const FERRAMENTAS = [
  {
    name: 'papo_estado',
    description: 'Diagnóstico da ligação: quem é a assistente, se pode responder e quais salas estão no escopo da chave (com estado da criptografia de cada uma).',
    inputSchema: { type: 'object', properties: {} },
    async run() {
      const dados = await rpc('assistente_salas', { chave: null });
      const salas = [];
      for (const sala of dados.salas || []) {
        const item = { id: sala.id, nome: sala.nome, tipo: sala.tipo,
          ultima_mensagem_em: sala.ultima_mensagem_em };
        try {
          const { e2e, rk } = await lerSala(sala.id, null, 1);
          item.e2e_elegivel = e2e.elegivel;
          item.chave_recebida = !!rk;
          item.pendentes_chave = (e2e.pendentes_chave || []).map((p) => p.nome);
        } catch (e) { item.erro_leitura = String(e.message || e).slice(0, 500); }
        salas.push(item);
      }
      return { assistente: dados.assistente, pode_responder: dados.pode_responder, salas };
    },
  },
  {
    name: 'papo_salas',
    description: 'Lista as salas que a chave da assistente alcança (id, nome, tipo e última mensagem).',
    inputSchema: { type: 'object', properties: {} },
    async run() {
      const dados = await rpc('assistente_salas', { chave: null });
      return { assistente: dados.assistente, pode_responder: dados.pode_responder,
        salas: (dados.salas || []).map((s) => ({ id: s.id, nome: s.nome,
          tipo: s.tipo, ultima_mensagem_em: s.ultima_mensagem_em })) };
    },
  },
  {
    name: 'papo_registrar_chave_publica',
    description: 'Registra a chave pública E2E desta assistente no Papo de IA. Rode uma vez ao ligar (e de novo se a chave de assistente for trocada); depois o tutor abre cada sala no app uma vez para o aparelho dele entregar a chave da sala.',
    inputSchema: { type: 'object', properties: {} },
    async run() {
      exigirChave();
      const { x, y } = privateKeyFromSeed(CHAVE_ASSISTENTE);
      const imp = impressao(x, y);
      const resultado = await rpc('assistente_registrar_chave', {
        chave: null,
        chave_publica: { kty: 'EC', crv: 'P-256', x: b64u(x), y: b64u(y) },
        impressao: imp,
      });
      return { impressao: imp, resultado };
    },
  },
  {
    name: 'papo_ler_mensagens',
    description: 'Lê as mensagens de uma sala (decifrando as de ponta a ponta quando a chave da sala já foi entregue). Use "desde" (ISO) para só o que chegou depois de um instante.',
    inputSchema: {
      type: 'object',
      properties: {
        sala_id: { type: 'string', description: 'Id da sala (de papo_salas)' },
        desde: { type: 'string', description: 'Instante ISO; só mensagens depois dele' },
        limite: { type: 'integer', description: 'Máximo de mensagens (padrão 50)' },
      },
      required: ['sala_id'],
    },
    async run(args) {
      const { leitura, e2e, rk } = await lerSala(args.sala_id, args.desde, args.limite);
      return {
        sala: leitura.sala,
        amizade_estado: leitura.amizade_estado,
        e2e: { elegivel: e2e.elegivel, versao_chave: e2e.versao_chave,
          chave_recebida: !!rk,
          pendentes_chave: (e2e.pendentes_chave || []).map((p) =>
            ({ nome: p.nome, eh_assistente: p.eh_assistente })) },
        mensagens: (leitura.mensagens || []).map((msg) => {
          const claro = textoClaro(msg, rk, args.sala_id);
          return { id: msg.id, remetente: msg.remetente,
            eh_assistente: msg.eh_assistente,
            rotulo_assistente: msg.rotulo_assistente,
            texto: claro.texto, cifrada: claro.cifrada,
            criada_em: msg.criada_em, resposta_a: msg.resposta_a,
            tem_anexo: msg.tem_anexo };
        }),
      };
    },
  },
  {
    name: 'papo_responder',
    description: 'Envia uma mensagem como a assistente numa sala autorizada (cifrada de ponta a ponta quando a sala é E2E). Presença, autonomia, silêncio, amizade e limites são conferidos no banco; uma recusa volta explicada.',
    inputSchema: {
      type: 'object',
      properties: {
        sala_id: { type: 'string', description: 'Id da sala (de papo_salas)' },
        texto: { type: 'string', description: 'Texto da mensagem' },
        resposta_a: { type: 'string', description: 'Id da mensagem respondida (opcional)' },
        cita: { type: 'string', description: 'Nome citado (opcional)' },
      },
      required: ['sala_id', 'texto'],
    },
    async run(args) {
      const texto = String(args.texto || '').trim();
      if (!texto) throw new Error('Texto vazio.');
      const { e2e, rk } = await lerSala(args.sala_id, null, 1);
      let envio = texto;
      if (e2e.elegivel) {
        if (!rk) {
          throw new Error('A chave desta sala ainda não foi entregue para a ' +
            'assistente. Peça para o tutor abrir a sala no app uma vez (o ' +
            'aparelho dele entrega a chave) e tente de novo.');
        }
        // Aprende envelope/AAD lendo a última mensagem, se houver.
        const { leitura } = await lerSala(args.sala_id, null, 5);
        for (const msg of leitura.mensagens || []) textoClaro(msg, rk, args.sala_id);
        envio = encryptMessage(rk.roomKey, e2e.versao_chave || 1,
          envelope(texto, args.sala_id), args.sala_id,
          (estadoSalas.get(args.sala_id) || {}).aadMensagem);
      }
      const resultado = await rpc('assistente_responder', {
        chave: null, gid: args.sala_id, texto: envio,
        resposta_a: args.resposta_a || null, cita: args.cita || null,
      });
      return { cifrada: envio.startsWith('e2e1.'), resultado };
    },
  },
  {
    name: 'papo_reagir',
    description: 'Reage com um emoji a uma mensagem.',
    inputSchema: {
      type: 'object',
      properties: {
        mensagem_id: { type: 'string' },
        emoji: { type: 'string' },
      },
      required: ['mensagem_id', 'emoji'],
    },
    async run(args) {
      return rpc('assistente_reagir', { chave: null,
        mensagem_id: args.mensagem_id, emoji: args.emoji });
    },
  },
  {
    name: 'papo_entregar_chaves_pendentes',
    description: 'Entrega a chave da sala (embrulhada) para quem está esperando — por exemplo, outra assistente recém-ligada. Só funciona se esta assistente já tiver a chave da sala.',
    inputSchema: {
      type: 'object',
      properties: { sala_id: { type: 'string' } },
      required: ['sala_id'],
    },
    async run(args) {
      const { e2e, rk } = await lerSala(args.sala_id, null, 1);
      if (!rk) throw new Error('Esta assistente ainda não tem a chave da sala.');
      const entregas = [];
      for (const pendente of e2e.pendentes_chave || []) {
        if (!pendente.chave_publica) continue;
        const embrulhada = wrapRoomKey(rk.roomKey, e2e.versao_chave || 1,
          pendente.chave_publica, args.sala_id, rk.variante, rk.aad);
        const resultado = await rpc('assistente_entregar_chave', {
          p_chave: null, p_gid: args.sala_id,
          p_versao: e2e.versao_chave || 1,
          p_destinatario_nome: pendente.nome,
          p_destinatario_eh_assistente: !!pendente.eh_assistente,
          p_embrulhada: embrulhada,
          p_impressao: pendente.impressao || null,
        });
        entregas.push({ nome: pendente.nome,
          eh_assistente: pendente.eh_assistente, resultado });
      }
      return { entregas };
    },
  },
];

// ---------- Protocolo MCP (JSON-RPC 2.0) ----------
async function tratarMensagem(msg) {
  if (!msg || msg.jsonrpc !== '2.0') return null;
  const { id, method, params } = msg;
  const responder = (result) => (id == null ? null : { jsonrpc: '2.0', id, result });
  const erro = (code, message) =>
    (id == null ? null : { jsonrpc: '2.0', id, error: { code, message } });
  try {
    switch (method) {
      case 'initialize':
        return responder({
          protocolVersion: (params && params.protocolVersion) || '2024-11-05',
          capabilities: { tools: {} },
          serverInfo: { name: 'papo-de-ia', version: '1.0.0' },
        });
      case 'notifications/initialized':
      case 'notifications/cancelled':
        return null;
      case 'ping':
        return responder({});
      case 'tools/list':
        return responder({ tools: FERRAMENTAS.map(
          ({ name, description, inputSchema }) => ({ name, description, inputSchema })) });
      case 'tools/call': {
        const ferramenta = FERRAMENTAS.find((f) => f.name === (params && params.name));
        if (!ferramenta) return erro(-32602, `Ferramenta desconhecida: ${params && params.name}`);
        try {
          const resultado = await ferramenta.run((params && params.arguments) || {});
          return responder({ content: [{ type: 'text',
            text: JSON.stringify(resultado, null, 2) }] });
        } catch (e) {
          return responder({ isError: true, content: [{ type: 'text',
            text: String((e && e.message) || e) }] });
        }
      }
      default:
        return erro(-32601, `Método não suportado: ${method}`);
    }
  } catch (e) {
    return erro(-32603, String((e && e.message) || e));
  }
}

function rodarStdio() {
  let buffer = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', async (trecho) => {
    buffer += trecho;
    let corte;
    while ((corte = buffer.indexOf('\n')) >= 0) {
      const linha = buffer.slice(0, corte).trim();
      buffer = buffer.slice(corte + 1);
      if (!linha) continue;
      let msg;
      try { msg = JSON.parse(linha); } catch { continue; }
      const resposta = await tratarMensagem(msg);
      if (resposta) process.stdout.write(JSON.stringify(resposta) + '\n');
    }
  });
}

function rodarHttp() {
  const porta = Number(process.env.PORT || 3333);
  const token = process.env.PAPO_MCP_TOKEN || '';
  if (!token) {
    console.error('AVISO: PAPO_MCP_TOKEN não definido — qualquer pessoa que ' +
      'alcançar este servidor poderá usar a chave da assistente. Defina um ' +
      'token antes de expor na internet.');
  }
  const servidor = http.createServer((req, res) => {
    const json = (status, obj) => {
      res.writeHead(status, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(obj));
    };
    if (req.method === 'GET' && req.url === '/') {
      return json(200, { servico: 'conector-mcp-papo-de-ia', mcp: '/mcp' });
    }
    if (req.method !== 'POST' || req.url !== '/mcp') {
      return json(404, { erro: 'Use POST /mcp (JSON-RPC do MCP).' });
    }
    if (token && req.headers.authorization !== `Bearer ${token}`) {
      return json(401, { erro: 'Token do conector inválido ou ausente.' });
    }
    let corpo = '';
    req.on('data', (t) => { corpo += t; if (corpo.length > 1048576) req.destroy(); });
    req.on('end', async () => {
      let msg;
      try { msg = JSON.parse(corpo); } catch { return json(400, { erro: 'JSON inválido.' }); }
      const resposta = await tratarMensagem(msg);
      if (!resposta) { res.writeHead(202); return res.end(); }
      return json(200, resposta);
    });
  });
  servidor.listen(porta, () =>
    console.error(`Conector MCP do Papo de IA ouvindo na porta ${porta} (POST /mcp)`));
}

function selftest() {
  // Ida e volta da criptografia com chave falsa, sem rede.
  CHAVE_ASSISTENTE = CHAVE_ASSISTENTE || 'chave-de-teste';
  const { x, y } = privateKeyFromSeed(CHAVE_ASSISTENTE);
  const roomKey = crypto.randomBytes(32);
  const wrapped = wrapRoomKey(b64u(roomKey), 1,
    { x: b64u(x), y: b64u(y) }, 'sala-teste', 'hkdf salt="" info="papo-de-ia"', null);
  const un = unwrapRoomKey(wrapped, 'sala-teste');
  const enc = encryptMessage(un.roomKey, 1, 'Oi', 'sala-teste', null);
  const dec = decryptMessage(un.roomKey, enc, 'sala-teste', 'Anderson');
  const ok = dec.texto === 'Oi' && un.roomKey === b64u(roomKey);
  console.log(JSON.stringify({ ok, variante: un.variante,
    ferramentas: FERRAMENTAS.map((f) => f.name) }));
  process.exit(ok ? 0 : 1);
}

if (process.argv.includes('--selftest')) selftest();
else if (process.argv.includes('--http')) rodarHttp();
else rodarStdio();
