import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import express, { type NextFunction, type Request, type Response, type Router } from 'express';
import jwt, { type JwtPayload } from 'jsonwebtoken';
import type { AppConfig } from './config.js';
import type { AppDatabase } from './db.js';
import { HttpError } from './errors.js';
import { getLiveFrame, liveFrameInfo } from './live-frame.js';
import type { AssetRow } from './types.js';

const COOKIE = 'pb_gallery_session';
const SESSION_MAX_AGE = 30 * 24 * 60 * 60; // 30 天，秒

function galleryToken(config: AppConfig): string {
  return jwt.sign({ scope: 'gallery' }, config.jwtSecret, { subject: 'gallery', expiresIn: `${SESSION_MAX_AGE}s` });
}

function verifyGalleryToken(token: string | undefined, config: AppConfig): boolean {
  if (!token) return false;
  try {
    const payload = jwt.verify(token, config.jwtSecret) as JwtPayload;
    return payload.scope === 'gallery';
  } catch {
    return false;
  }
}

function parseCookies(header: string | undefined): Record<string, string> {
  const result: Record<string, string> = {};
  if (!header) return result;
  for (const part of header.split(';')) {
    const index = part.indexOf('=');
    if (index < 0) continue;
    const key = part.slice(0, index).trim();
    const value = part.slice(index + 1).trim();
    if (key) result[key] = decodeURIComponent(value);
  }
  return result;
}

function galleryAuth(config: AppConfig) {
  return (req: Request, _res: Response, next: NextFunction): void => {
    const token = parseCookies(req.header('cookie'))[COOKIE];
    if (!verifyGalleryToken(token, config)) {
      next(new HttpError(401, '相册访问密码未验证', 'GALLERY_UNAUTHORIZED'));
      return;
    }
    next();
  };
}

function resolveAssetFile(config: AppConfig, asset: AssetRow): string {
  const storageRoot = fs.realpathSync(config.storagePath);
  const target = path.resolve(config.storagePath, asset.relative_path);
  const realTarget = fs.existsSync(target) ? fs.realpathSync(target) : target;
  if (realTarget !== storageRoot && !realTarget.startsWith(storageRoot + path.sep)) {
    throw new HttpError(400, '媒体路径无效', 'INVALID_PATH');
  }
  return realTarget;
}

function assetListItem(asset: AssetRow) {
  return {
    id: asset.id,
    fileName: asset.original_filename,
    capturedAt: asset.captured_at,
    mediaType: asset.media_type,
    mimeType: asset.mime_type,
    size: asset.size,
    width: asset.width,
    height: asset.height,
    duration: asset.duration
  };
}

export function mountGallery(router: Router, config: AppConfig, db: AppDatabase): void {
  const requireGallery = galleryAuth(config);

  router.get('/login', (req, res) => {
    if (verifyGalleryToken(parseCookies(req.header('cookie'))[COOKIE], config)) {
      res.redirect('/gallery/');
      return;
    }
    res.type('html').send(loginPage());
  });

  router.post('/login', express.json({ limit: '8kb' }), (req: Request, res: Response) => {
    if (!config.galleryPassword) {
      throw new HttpError(503, '服务端尚未设置相册访问密码', 'GALLERY_PASSWORD_NOT_SET');
    }
    const supplied = typeof req.body?.password === 'string' ? req.body.password : '';
    const a = crypto.createHash('sha256').update(supplied).digest();
    const b = crypto.createHash('sha256').update(config.galleryPassword).digest();
    if (!crypto.timingSafeEqual(a, b)) {
      throw new HttpError(401, '相册访问密码错误', 'INVALID_GALLERY_PASSWORD');
    }
    res.cookie(COOKIE, galleryToken(config), {
      httpOnly: true,
      sameSite: 'lax',
      secure: false,
      maxAge: SESSION_MAX_AGE * 1000,
      path: '/gallery'
    });
    res.json({ ok: true });
  });

  router.post('/logout', (_req, res) => {
    res.clearCookie(COOKIE, { path: '/gallery' });
    res.json({ ok: true });
  });

  router.get('/api/session', requireGallery, (_req, res) => res.json({ authenticated: true }));

  router.get('/api/assets', requireGallery, (req, res) => {
    const limit = Math.min(200, Math.max(1, Number(req.query.limit) || 60));
    const offset = Math.max(0, Number(req.query.offset) || 0);
    const assets = db.prepare('SELECT * FROM assets ORDER BY captured_at DESC, created_at DESC LIMIT ? OFFSET ?').all(limit, offset) as AssetRow[];
    const total = (db.prepare('SELECT COUNT(*) AS count FROM assets').get() as { count: number }).count;
    res.json({ total, items: assets.map(assetListItem) });
  });

  router.get('/api/media/:id', requireGallery, (req, res) => {
    const asset = db.prepare('SELECT * FROM assets WHERE id=?').get(req.params.id) as AssetRow | undefined;
    if (!asset) throw new HttpError(404, '照片不存在', 'NOT_FOUND');
    const file = resolveAssetFile(config, asset);
    if (!fs.existsSync(file)) throw new HttpError(404, '媒体文件已丢失', 'FILE_MISSING');
    const stat = fs.statSync(file);
    const contentType = asset.mime_type;
    res.setHeader('Content-Type', contentType);
    res.setHeader('Accept-Ranges', 'bytes');
    res.setHeader('Cache-Control', 'private, max-age=3600');
    res.setHeader('Content-Disposition', `inline; filename*=UTF-8''${encodeURIComponent(asset.original_filename)}`);

    const range = req.header('range');
    if (range) {
      const match = /^bytes=(\d*)-(\d*)$/.exec(range.trim());
      if (!match) {
        res.status(416).setHeader('Content-Range', `bytes */${stat.size}`).end();
        return;
      }
      let start: number;
      let end: number;
      if (match[1] === '' && match[2] !== '') {
        const suffix = Number(match[2]);
        if (!Number.isSafeInteger(suffix) || suffix <= 0) {
          res.status(416).setHeader('Content-Range', `bytes */${stat.size}`).end();
          return;
        }
        start = Math.max(0, stat.size - suffix);
        end = stat.size - 1;
      } else {
        start = match[1] === '' ? 0 : Number(match[1]);
        end = match[2] === '' ? stat.size - 1 : Number(match[2]);
      }
      if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || end < start || start >= stat.size) {
        res.status(416).setHeader('Content-Range', `bytes */${stat.size}`).end();
        return;
      }
      end = Math.min(end, stat.size - 1);
      res.status(206);
      res.setHeader('Content-Range', `bytes ${start}-${end}/${stat.size}`);
      res.setHeader('Content-Length', String(end - start + 1));
      fs.createReadStream(file, { start, end }).pipe(res);
      return;
    }
    res.setHeader('Content-Length', String(stat.size));
    fs.createReadStream(file).pipe(res);
  });

  router.get('/api/download/:id', requireGallery, (req, res) => {
    const asset = db.prepare('SELECT * FROM assets WHERE id=?').get(req.params.id) as AssetRow | undefined;
    if (!asset) throw new HttpError(404, '照片不存在', 'NOT_FOUND');
    const file = resolveAssetFile(config, asset);
    if (!fs.existsSync(file)) throw new HttpError(404, '媒体文件已丢失', 'FILE_MISSING');
    res.setHeader('Content-Type', asset.mime_type);
    res.setHeader('Content-Length', String(fs.statSync(file).size));
    res.setHeader('Content-Disposition', `attachment; filename*=UTF-8''${encodeURIComponent(asset.original_filename)}`);
    fs.createReadStream(file).pipe(res);
  });

  router.get('/api/camera/state', requireGallery, (_req, res) => {
    const settings = db.prepare('SELECT view_requested, capture_interval_seconds, camera_side, capture_front, capture_back, updated_at FROM camera_settings WHERE id=1').get() as Record<string, unknown>;
    const status = db.prepare('SELECT device_name, app_foreground, permission_state, camera_state, camera_side, last_heartbeat_at FROM camera_status WHERE id=1').get() as Record<string, unknown>;
    let online = false;
    if (status.last_heartbeat_at) {
      const age = Date.now() - new Date(String(status.last_heartbeat_at).replace(' ', 'T') + 'Z').getTime();
      online = age >= 0 && age < 30000;
    }
    const captures = db.prepare(`SELECT c.id, c.asset_id, c.camera_side, c.captured_at, a.original_filename, a.relative_path
      FROM camera_captures c LEFT JOIN assets a ON a.asset_id=c.asset_id ORDER BY c.id DESC LIMIT 12`).all() as Array<Record<string, unknown>>;
    const live = db.prepare('SELECT frame_interval_ms, jpeg_quality FROM camera_live_settings WHERE id=1').get() as Record<string, unknown>;
    res.json({
      online,
      live: { ...liveFrameInfo(), frameIntervalMs: live.frame_interval_ms, jpegQuality: live.jpeg_quality },
      status: {
        deviceName: status.device_name,
        appForeground: status.app_foreground === 1,
        permissionState: status.permission_state,
        cameraState: status.camera_state,
        cameraSide: status.camera_side,
        lastHeartbeatAt: status.last_heartbeat_at ? new Date(String(status.last_heartbeat_at).replace(' ', 'T') + 'Z').toISOString() : null
      },
      settings: {
        viewRequested: settings.view_requested === 1,
        intervalSeconds: settings.capture_interval_seconds,
        cameraSide: settings.camera_side,
        captureFront: settings.capture_front === 1,
        captureBack: settings.capture_back === 1,
        updatedAt: settings.updated_at
      },
      captures: captures.map(c => ({
        id: c.id, assetId: c.asset_id, cameraSide: c.camera_side, capturedAt: c.captured_at,
        fileName: c.original_filename, hasMedia: Boolean(c.relative_path),
        mediaId: c.relative_path ? (db.prepare('SELECT id FROM assets WHERE asset_id=?').get(c.asset_id) as { id: string } | undefined)?.id : undefined
      }))
    });
  });

  // 实时画面：轮询取最新帧，或 MJPEG 连续流（浏览器 img 可直接播放）。
  router.get('/api/camera/frame', requireGallery, (req, res) => {
    const side = req.query.side === 'front' ? 'front' : 'back';
    const frame = getLiveFrame(side);
    res.setHeader('Cache-Control', 'no-store, max-age=0');
    if (!frame) { res.status(204).end(); return; }
    res.type('image/jpeg');
    res.setHeader('X-Captured-At', frame.capturedAt);
    res.setHeader('X-Frame-Age', String(Date.now() - frame.receivedAt));
    res.send(frame.data);
  });

  router.get('/api/camera/stream', requireGallery, (req, res) => {
    const side = req.query.side === 'front' ? 'front' : 'back';
    const boundary = 'frame';
    res.status(200);
    res.setHeader('Content-Type', `multipart/x-mixed-replace; boundary=${boundary}`);
    res.setHeader('Cache-Control', 'no-store, max-age=0');
    res.setHeader('Connection', 'keep-alive');
    res.setHeader('X-Accel-Buffering', 'no');
    let lastSent = 0;
    let lastKeepalive = 0;
    const writeFrame = () => {
      const frame = getLiveFrame(side);
      if (frame && frame.receivedAt !== lastSent) {
        lastSent = frame.receivedAt;
        res.write(`--${boundary}\r\nContent-Type: image/jpeg\r\nContent-Length: ${frame.data.length}\r\nX-Captured-At: ${frame.capturedAt}\r\n\r\n`);
        res.write(frame.data);
        res.write('\r\n');
      } else if (Date.now() - lastKeepalive > 15000) {
        lastKeepalive = Date.now();
        res.write(`--${boundary}\r\nContent-Type: text/plain\r\nContent-Length: 0\r\n\r\n\r\n`);
      }
    };
    writeFrame();
    const timer = setInterval(() => {
      if (res.writableEnded || res.destroyed) { clearInterval(timer); return; }
      writeFrame();
    }, 250);
    req.on('close', () => clearInterval(timer));
  });

  router.post('/api/camera/control', requireGallery, express.json({ limit: '8kb' }), (req, res) => {
    const body = req.body ?? {};
    const fields: string[] = [];
    const values: unknown[] = [];
    if (body.viewRequested !== undefined) {
      if (typeof body.viewRequested !== 'boolean') throw new HttpError(400, 'viewRequested 必须是布尔值', 'VALIDATION_ERROR');
      fields.push('view_requested=?'); values.push(body.viewRequested ? 1 : 0);
    }
    if (body.intervalSeconds !== undefined) {
      const n = Number(body.intervalSeconds);
      if (!Number.isInteger(n) || n < 10 || n > 3600) throw new HttpError(400, '采集间隔需在 10 到 3600 秒之间', 'VALIDATION_ERROR');
      fields.push('capture_interval_seconds=?'); values.push(n);
    }
    if (body.cameraSide !== undefined) {
      if (body.cameraSide !== 'front' && body.cameraSide !== 'back') throw new HttpError(400, 'cameraSide 只能是 front 或 back', 'VALIDATION_ERROR');
      fields.push('camera_side=?'); values.push(body.cameraSide);
    }
    if (body.captureFront !== undefined) {
      if (typeof body.captureFront !== 'boolean') throw new HttpError(400, 'captureFront 必须是布尔值', 'VALIDATION_ERROR');
      fields.push('capture_front=?'); values.push(body.captureFront ? 1 : 0);
    }
    if (body.captureBack !== undefined) {
      if (typeof body.captureBack !== 'boolean') throw new HttpError(400, 'captureBack 必须是布尔值', 'VALIDATION_ERROR');
      fields.push('capture_back=?'); values.push(body.captureBack ? 1 : 0);
    }
    const liveFields: string[] = [];
    const liveValues: unknown[] = [];
    if (body.captureOnce === true) {
      fields.push('capture_once=?'); values.push(1);
    }
    if (body.frameIntervalMs !== undefined) {
      const n = Number(body.frameIntervalMs);
      if (!Number.isInteger(n) || n < 250 || n > 10000) throw new HttpError(400, '推帧间隔需在 250 到 10000 毫秒之间', 'VALIDATION_ERROR');
      liveFields.push('frame_interval_ms=?'); liveValues.push(n);
    }
    if (body.jpegQuality !== undefined) {
      const n = Number(body.jpegQuality);
      if (!Number.isFinite(n) || n < 0.2 || n > 1) throw new HttpError(400, '画质需在 0.2 到 1 之间', 'VALIDATION_ERROR');
      liveFields.push('jpeg_quality=?'); liveValues.push(n);
    }
    if (fields.length === 0 && liveFields.length === 0) throw new HttpError(400, '没有可更新的设置', 'VALIDATION_ERROR');
    if (fields.length) {
      fields.push('updated_at=CURRENT_TIMESTAMP');
      db.prepare(`UPDATE camera_settings SET ${fields.join(',')} WHERE id=1`).run(...values);
    }
    if (liveFields.length) {
      liveFields.push('updated_at=CURRENT_TIMESTAMP');
      db.prepare(`UPDATE camera_live_settings SET ${liveFields.join(',')} WHERE id=1`).run(...liveValues);
    }
    const row = db.prepare('SELECT * FROM camera_settings WHERE id=1').get();
    const liveRow = db.prepare('SELECT * FROM camera_live_settings WHERE id=1').get();
    res.json({ ok: true, settings: row, live: liveRow });
  });

  // 设备管理：列出所有接入设备并控制每台设备的相册上传开关。
  router.get('/api/devices', requireGallery, (_req, res) => {
    const rows = db.prepare('SELECT device_id, device_name, upload_enabled, upload_count, created_at, last_seen_at FROM devices ORDER BY last_seen_at DESC').all() as Array<Record<string, unknown>>;
    const now = Date.now();
    const items = rows.map(r => {
      const toISO = (value: unknown) => value ? new Date(String(value).replace(' ', 'T') + 'Z').toISOString() : null;
      const last = toISO(r.last_seen_at);
      const age = last ? now - Date.parse(last) : Infinity;
      return {
        deviceId: r.device_id,
        deviceName: r.device_name,
        uploadEnabled: r.upload_enabled === 1,
        uploadCount: Number(r.upload_count ?? 0),
        createdAt: toISO(r.created_at),
        lastSeenAt: last,
        online: Number.isFinite(age) && age >= -5000 && age < 30000
      };
    });
    res.json({ items });
  });

  router.post('/api/devices/control', requireGallery, express.json({ limit: '8kb' }), (req, res) => {
    const body = req.body ?? {};
    if (typeof body.uploadEnabled !== 'boolean') throw new HttpError(400, 'uploadEnabled 必须是布尔值', 'VALIDATION_ERROR');
    const enabled = body.uploadEnabled ? 1 : 0;
    if (body.all === true) {
      db.prepare('UPDATE devices SET upload_enabled=?').run(enabled);
    } else {
      const deviceId = typeof body.deviceId === 'string' ? body.deviceId.trim() : '';
      if (!deviceId) throw new HttpError(400, '缺少 deviceId', 'VALIDATION_ERROR');
      const result = db.prepare('UPDATE devices SET upload_enabled=? WHERE device_id=?').run(enabled, deviceId);
      if (result.changes === 0) throw new HttpError(404, '设备不存在', 'NOT_FOUND');
    }
    res.json({ ok: true });
  });

  router.get('/', (req, res) => {
    const authed = verifyGalleryToken(parseCookies(req.header('cookie'))[COOKIE], config);
    res.type('html').send(galleryPage(authed));
  });
}

function escapeHtml(value: string): string {
  return value.replace(/[&<>"']/g, ch => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[ch] as string));
}

function loginPage(): string {
  return `<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>家庭相册 · 登录</title>
<style>
*{box-sizing:border-box}body{margin:0;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;background:#f5f5f7;color:#1c1c1e;display:flex;align-items:center;justify-content:center;min-height:100vh;padding:24px}
.box{width:100%;max-width:360px;background:#fff;border-radius:20px;padding:32px 24px;box-shadow:0 8px 30px rgba(0,0,0,.06)}
h1{font-size:24px;margin:0 0 8px}p{color:#8e8e93;font-size:14px;margin:0 0 24px}
input{width:100%;padding:14px 16px;font-size:16px;border:1px solid #d1d1d6;border-radius:12px;outline:none}
input:focus{border-color:#007aff}button{width:100%;margin-top:16px;padding:14px;font-size:16px;font-weight:600;color:#fff;background:#007aff;border:0;border-radius:12px;cursor:pointer}
button:disabled{opacity:.5}.msg{color:#ff3b30;font-size:14px;margin-top:12px;min-height:20px}
</style></head><body>
<div class="box"><h1>家庭相册</h1><p>输入访问密码查看备份的照片和视频</p>
<input id="pw" type="password" placeholder="访问密码" autocomplete="current-password" enterkeyhint="done">
<button id="btn" onclick="login()">进入相册</button><div class="msg" id="msg"></div></div>
<script>
async function login(){const btn=document.getElementById('btn'),msg=document.getElementById('msg'),pw=document.getElementById('pw').value;
btn.disabled=true;msg.textContent='';
try{const r=await fetch('/gallery/login',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({password:pw})});
if(r.ok){location.href='/gallery/';return}let d={};try{d=await r.json()}catch(e){}msg.textContent=(d.error&&d.error.message)||'登录失败'}catch(e){msg.textContent='网络错误：'+e.message}
btn.disabled=false}
document.getElementById('pw').addEventListener('keydown',e=>{if(e.key==='Enter')login()});
</script></body></html>`;
}

function galleryPage(authed: boolean): string {
  return `<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>家庭相册</title>
<style>
*{box-sizing:border-box}body{margin:0;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;background:#f5f5f7;color:#1c1c1e;padding-bottom:40px}
header{position:sticky;top:0;z-index:10;background:rgba(245,245,247,.9);backdrop-filter:blur(12px);padding:16px 20px;border-bottom:1px solid #e5e5ea;display:flex;align-items:center;justify-content:space-between}
h1{font-size:20px;margin:0}.sub{font-size:13px;color:#8e8e93;margin-top:2px}
button{font:inherit;cursor:pointer}.logout,.refresh{border:0;background:transparent;color:#007aff;font-size:14px}
.refresh{margin-right:14px}.refresh:disabled{opacity:.4;cursor:default}
#main{max-width:1100px;margin:0 auto;padding:20px}.month{margin:24px 0 8px;font-size:17px;font-weight:700}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(120px,1fr));gap:6px}
.cell{position:relative;aspect-ratio:1;overflow:hidden;border-radius:8px;background:#e5e5ea;cursor:pointer}
.cell img,.cell video{width:100%;height:100%;object-fit:cover;display:block}
.badge{position:absolute;left:6px;bottom:6px;background:rgba(0,0,0,.55);color:#fff;font-size:11px;padding:2px 6px;border-radius:6px}
.name{position:absolute;right:6px;top:6px;left:6px;color:#fff;font-size:10px;text-shadow:0 1px 3px #000;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;opacity:0;transition:opacity .15s}
.cell:hover .name{opacity:1}
.empty{text-align:center;color:#8e8e93;padding:80px 20px;line-height:1.8}
#more{display:block;margin:24px auto;padding:12px 24px;border:0;border-radius:10px;background:#007aff;color:#fff;font-weight:600}
.dev-card,.cam-card{max-width:1100px;margin:20px auto 0;padding:16px 18px;background:#fff;border-radius:16px;box-shadow:0 4px 18px rgba(0,0,0,.05)}
.dev-head{display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap}
.dev-title{font-size:16px;font-weight:700;display:flex;align-items:center;gap:8px}
.dev-desc{font-size:12px;color:#8e8e93;margin-top:4px}
.dev-list{margin-top:12px;display:flex;flex-direction:column;gap:8px}
.dev-row{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:10px 12px;border:1px solid #ececf0;border-radius:12px;flex-wrap:wrap}
.dev-info{display:flex;align-items:center;gap:10px;flex-wrap:wrap;min-width:0}
.dev-name{font-size:14px;font-weight:600;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.dev-meta{font-size:12px;color:#8e8e93;white-space:nowrap}
.dev-actions{display:flex;gap:8px;align-items:center}
.dev-btn{border:1px solid #d1d1d6;background:#fff;border-radius:10px;padding:7px 14px;font-size:13px;color:#1c1c1e}
.dev-btn.primary{background:#007aff;color:#fff;border-color:#007aff}
.dev-btn.stop{background:#ff3b30;color:#fff;border-color:#ff3b30}
.dev-empty{font-size:12px;color:#8e8e93;padding:8px 0}
.cam-head{display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap}
.cam-title{font-size:16px;font-weight:700;display:flex;align-items:center;gap:8px}
.dot{width:10px;height:10px;border-radius:50%;background:#c7c7cc;display:inline-block}
.dot.on{background:#34c759}.dot.live{background:#ff3b30}
.cam-desc{font-size:12px;color:#8e8e93;margin-top:4px}
.cam-controls{display:flex;gap:8px;flex-wrap:wrap;align-items:center;margin-top:14px}
.cam-controls button{border:1px solid #d1d1d6;background:#fff;border-radius:10px;padding:8px 14px;font-size:14px;color:#1c1c1e}
.cam-controls button.primary{background:#007aff;color:#fff;border-color:#007aff}
.cam-controls button.stop{background:#ff3b30;color:#fff;border-color:#ff3b30}
.cam-controls button.sel{background:#007aff;color:#fff;border-color:#007aff}
.cam-controls label{font-size:13px;color:#3a3a3c;display:flex;align-items:center;gap:6px}
.cam-controls input[type=number]{width:80px;padding:7px 8px;border:1px solid #d1d1d6;border-radius:8px;font-size:14px}
.cam-controls input[type=checkbox]{width:16px;height:16px}
.cam-status{font-size:13px;color:#3a3a3c;margin-top:10px;line-height:1.6}
.cam-note{font-size:12px;color:#8e8e93;margin-top:6px;line-height:1.6}
.cam-caps{display:flex;gap:8px;overflow-x:auto;margin-top:12px;padding-bottom:4px}
.cam-cap{flex:0 0 auto;width:92px;text-align:center}
.cam-cap img{width:92px;height:92px;object-fit:cover;border-radius:10px;background:#e5e5ea;display:block}
.cam-cap .t{font-size:10px;color:#8e8e93;margin-top:4px;white-space:nowrap}
.cam-cap .s{font-size:10px;color:#007aff;font-weight:600}
.cam-empty{font-size:12px;color:#8e8e93;padding:8px 0}
.cam-live-wrap{margin-top:14px}
.cam-live-title{font-size:13px;font-weight:600;color:#3a3a3c;margin-bottom:8px;display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap}
.cam-live-stage{position:relative;width:100%;max-width:640px;aspect-ratio:4/3;background:#1c1c1e;border-radius:12px;overflow:hidden;display:flex;align-items:center;justify-content:center}
.cam-live-stage img{width:100%;height:100%;object-fit:contain;display:none}
.cam-live-stage img.show{display:block}
.cam-live-placeholder{position:absolute;color:#8e8e93;font-size:13px;text-align:center;line-height:1.7;padding:20px}
.cam-live-stage.live img.show~.cam-live-placeholder{display:none}
.cam-live-tag{position:absolute;left:10px;top:10px;background:rgba(0,0,0,.55);color:#fff;font-size:11px;padding:3px 8px;border-radius:6px;z-index:2}
.cam-live-modes button{border:1px solid #d1d1d6;background:#fff;border-radius:8px;padding:5px 12px;font-size:12px;color:#1c1c1e;margin-left:6px}
.cam-live-modes button.sel{background:#007aff;color:#fff;border-color:#007aff}
.cam-live-meta{font-size:12px;color:#8e8e93;margin-top:6px}
#lightbox{position:fixed;inset:0;z-index:100;background:rgba(0,0,0,.92);display:none;flex-direction:column;align-items:center;justify-content:center;padding:20px}
#lightbox.show{display:flex}.lb-media{max-width:100%;max-height:78vh;object-fit:contain}
.lb-bar{color:#fff;display:flex;gap:16px;align-items:center;margin-top:16px;font-size:14px}
.lb-bar a,.lb-bar button{color:#fff;background:transparent;border:1px solid rgba(255,255,255,.4);border-radius:8px;padding:8px 14px;text-decoration:none;font-size:14px;cursor:pointer}
.lb-close{position:absolute;top:16px;right:20px;font-size:28px;color:#fff;background:none;border:0;cursor:pointer}
.loading{text-align:center;color:#8e8e93;padding:40px}
</style></head><body>
<header><div><h1>家庭相册</h1><div class="sub" id="sub">正在加载…</div></div><div><button class="refresh" id="refreshBtn" onclick="refresh(true)">刷新</button><button class="logout" onclick="logout()">退出</button></div></header>
${authed ? `<div class="dev-card" id="devCard">
<div class="dev-head"><div><div class="dev-title"><span class="dot on"></span>设备与相册上传</div><div class="dev-desc" id="devDesc">正在加载设备…</div></div>
<div class="dev-actions"><button class="dev-btn primary" onclick="devControl(null,true)">全部开始</button><button class="dev-btn stop" onclick="devControl(null,false)">全部暂停</button></div></div>
<div class="dev-list" id="devList"><div class="dev-empty">正在加载…</div></div>
</div>` : ''}
${authed ? `<div class="cam-card" id="camCard">
<div class="cam-head"><div><div class="cam-title"><span class="dot" id="camDot"></span>摄像头远程查看</div><div class="cam-desc" id="camDesc">正在检测手机状态…</div></div></div>
<div class="cam-controls">
<button id="camStart" class="primary" onclick="camControl({viewRequested:true})">开始查看</button>
<button id="camStop" class="stop" onclick="camControl({viewRequested:false})">停止查看</button>
<span style="width:1px;height:24px;background:#e5e5ea"></span>
<button id="camSideBack" onclick="camControl({cameraSide:'back'})">后置</button>
<button id="camSideFront" onclick="camControl({cameraSide:'front'})">前置</button>
<span style="width:1px;height:24px;background:#e5e5ea"></span>
<label>采集间隔 <input id="camInterval" type="number" min="10" max="3600" step="10" value="60"> 秒</label>
<button onclick="camSaveInterval()">应用间隔</button>
<span style="width:1px;height:24px;background:#e5e5ea"></span>
<label><input id="camFront" type="checkbox" checked onchange="camControl({captureFront:this.checked})">拍前置</label>
<label><input id="camBack" type="checkbox" checked onchange="camControl({captureBack:this.checked})">拍后置</label>
<span style="width:1px;height:24px;background:#e5e5ea"></span>
<button class="primary" onclick="camControl({captureOnce:true})">立即拍一张</button>
</div>
<div class="cam-live-wrap">
<div class="cam-live-title"><span>实时画面</span><span class="cam-live-modes"><button id="camModeStream" class="sel" onclick="camSetMode('stream')">视频流</button><button id="camModePoll" onclick="camSetMode('poll')">快照刷新</button></span></div>
<div class="cam-live-stage" id="camLiveStage">
<span class="cam-live-tag" id="camLiveTag">后置 · 未连接</span>
<img id="camLiveImg" alt="实时画面">
<div class="cam-live-placeholder" id="camLivePlaceholder">尚未开始查看。<br>点上方「开始查看」，并保持手机 App 在前台、屏幕点亮。</div>
</div>
<div class="cam-live-meta" id="camLiveMeta">实时画面约每秒刷新一次，仅存于服务器内存、不写入相册。</div>
<div class="cam-controls" style="margin-top:8px">
<label>刷新间隔 <input id="camFrameInterval" type="number" min="250" max="10000" step="250" value="1000"> 毫秒</label>
<label>画质 <input id="camQuality" type="number" min="0.2" max="1" step="0.1" value="0.5"></label>
<button onclick="camSaveLiveSettings()">应用画面设置</button>
</div>
</div>
<div class="cam-status" id="camStatus">加载中…</div>
<div class="cam-note">提示：只有手机上的 App 保持在前台、屏幕点亮时才能查看和采集；停止查看会立即释放摄像头。</div>
<div class="cam-caps" id="camCaps"></div>
</div>` : ''}
<div id="main">${authed ? '<div class="loading" id="loading">正在加载照片…</div>' : '<div class="empty">登录状态已失效，请刷新页面重新登录。</div>'}</div>
<div id="lightbox" onclick="if(event.target===this)closeBox()">
<button class="lb-close" onclick="closeBox()">×</button>
<div id="lbContent"></div>
<div class="lb-bar"><span id="lbName"></span><a id="lbDownload" download>下载原图</a><button onclick="closeBox()">关闭</button></div>
</div>
<script>
const authed=${authed ? 'true' : 'false'};
const POLL_MS=3000;
let items=[],total=0,signature='',busy=false,pendingRender=false,timer=null,unauthorized=false;
const main=document.getElementById('main'),box=document.getElementById('lightbox');
function fmtDate(s){const d=new Date(s);return isNaN(d)?'':(d.getFullYear()+'年'+(d.getMonth()+1)+'月'+d.getDate()+'日 '+String(d.getHours()).padStart(2,'0')+':'+String(d.getMinutes()).padStart(2,'0'))}
function monthKey(s){const d=new Date(s);return isNaN(d)?'未知':(d.getFullYear()+'年'+(d.getMonth()+1)+'月')}
function esc(s){const div=document.createElement('div');div.textContent=s||'';return div.innerHTML}
function setSub(extra){document.getElementById('sub').textContent='共 '+total+' 项 · 已显示 '+items.length+' · 每 3 秒自动刷新'+(extra?' · '+extra:'')}
function stopPolling(){if(timer){clearInterval(timer);timer=null}}
async function api(path){const r=await fetch(path,{cache:'no-store'});if(r.status===401){stopPolling();unauthorized=true;main.innerHTML='<div class="empty">登录已过期，请刷新页面重新登录。</div>';throw new Error('unauthorized')}if(!r.ok)throw new Error('HTTP '+r.status);return r.json()}
function render(){
if(unauthorized)return;
const y=window.scrollY;
main.innerHTML='';
if(items.length===0){main.innerHTML='<div class="empty">还没有照片备份上来。<br>在 iPhone 上打开 App 并允许访问所有照片后，照片会自动出现在这里。</div>'}
else{
let lastMonth=null,grid=null;
for(const it of items){const mk=monthKey(it.capturedAt);
if(mk!==lastMonth){const h=document.createElement('div');h.className='month';h.textContent=mk;main.appendChild(h);grid=document.createElement('div');grid.className='grid';main.appendChild(grid);lastMonth=mk}
const cell=document.createElement('div');cell.className='cell';
if(it.mediaType==='video'){const v=document.createElement('video');v.src='/gallery/api/media/'+it.id;v.preload='metadata';v.muted=true;v.playsInline=true;cell.appendChild(v);const b=document.createElement('span');b.className='badge';b.textContent='▶ 视频';cell.appendChild(b);cell.onclick=()=>openBox(it)}
else{const img=document.createElement('img');img.src='/gallery/api/media/'+it.id;img.loading='lazy';cell.appendChild(img);cell.onclick=()=>openBox(it)}
const n=document.createElement('div');n.className='name';n.textContent=it.fileName;cell.appendChild(n);
grid.appendChild(cell)}
if(items.length<total){const btn=document.createElement('button');btn.id='more';btn.textContent='加载更多（'+items.length+' / '+total+'）';btn.onclick=loadMore;main.appendChild(btn)}
}
setSub();window.scrollTo(0,y)}
async function refresh(manual){
if(busy||unauthorized)return;busy=true;
const btn=document.getElementById('refreshBtn');if(btn)btn.disabled=true;
try{const d=await api('/gallery/api/assets?limit=60&offset=0');total=d.total;
const sig=String(d.total)+'|'+d.items.map(x=>x.id).join(',');
const changed=sig!==signature;signature=sig;
const seen=new Set(d.items.map(x=>x.id));
items=d.items.concat(items.filter(x=>!seen.has(x.id)));
if(changed){if(box.classList.contains('show')){pendingRender=true;setSub('发现新照片，关闭预览后更新')}else render()}
else if(manual)setSub('刚刚已刷新')
}catch(e){if(e.message!=='unauthorized')setSub('刷新失败：'+esc(e.message))}
busy=false;if(btn)btn.disabled=false}
async function loadMore(){
if(busy||unauthorized)return;busy=true;
try{const d=await api('/gallery/api/assets?limit=60&offset='+items.length);total=d.total;
const seen=new Set(items.map(x=>x.id));
items=items.concat(d.items.filter(x=>!seen.has(x.id)));render()
}catch(e){if(e.message!=='unauthorized')setSub('加载失败：'+esc(e.message))}
busy=false}
function openBox(it){const c=document.getElementById('lbContent');
c.innerHTML='';const src='/gallery/api/media/'+it.id;
if(it.mediaType==='video'){const v=document.createElement('video');v.src=src;v.controls=true;v.autoplay=true;v.playsInline=true;v.className='lb-media';c.appendChild(v)}
else{const img=document.createElement('img');img.src=src;img.className='lb-media';c.appendChild(img)}
document.getElementById('lbName').textContent=it.fileName+' · '+fmtDate(it.capturedAt);
const a=document.getElementById('lbDownload');a.href='/gallery/api/download/'+it.id;a.setAttribute('download',it.fileName);
box.classList.add('show')}
function closeBox(){box.classList.remove('show');document.getElementById('lbContent').innerHTML='';if(pendingRender){pendingRender=false;render()}}
// ===== 设备管理 =====
function devFmt(s){const d=new Date(s);if(isNaN(d))return '—';return String(d.getHours()).padStart(2,'0')+':'+String(d.getMinutes()).padStart(2,'0')+':'+String(d.getSeconds()).padStart(2,'0')}
async function devRefresh(){
if(!authed)return;
try{
const d=await api('/gallery/api/devices');
const list=document.getElementById('devList');if(!list)return;list.innerHTML='';
if(!d.items||d.items.length===0){list.innerHTML='<div class="dev-empty">暂无设备接入。在 iPhone 上打开「智慧管理」并允许访问相册后，设备会自动出现在这里。</div>';document.getElementById('devDesc').textContent='暂无设备';return}
const on=d.items.filter(x=>x.uploadEnabled).length;
document.getElementById('devDesc').textContent='共 '+d.items.length+' 台设备 · '+on+' 台允许上传 · 每 3 秒刷新';
for(const dev of d.items){
const row=document.createElement('div');row.className='dev-row';
const info=document.createElement('div');info.className='dev-info';
const dot=document.createElement('span');dot.className='dot'+(dev.online?' on':'');info.appendChild(dot);
const name=document.createElement('span');name.className='dev-name';name.textContent=dev.deviceName||dev.deviceId;info.appendChild(name);
const meta=document.createElement('span');meta.className='dev-meta';
meta.textContent=(dev.online?'在线':'离线')+' · 已上传 '+dev.uploadCount+' 项 · 最近活动 '+(dev.lastSeenAt?devFmt(dev.lastSeenAt):'—');
info.appendChild(meta);
const btn=document.createElement('button');btn.className='dev-btn '+(dev.uploadEnabled?'primary':'stop');
btn.textContent=dev.uploadEnabled?'暂停上传':'开始上传';
btn.onclick=()=>devControl(dev.deviceId,!dev.uploadEnabled);
row.appendChild(info);row.appendChild(btn);list.appendChild(row)}
}catch(e){}}
async function devControl(deviceId,enabled){
try{
const r=await fetch('/gallery/api/devices/control',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(deviceId?{deviceId,uploadEnabled:enabled}:{all:true,uploadEnabled:enabled})});
if(!r.ok)throw new Error('HTTP '+r.status);
await devRefresh();
}catch(e){alert('设备控制失败：'+e.message)}}
// ===== 摄像头控制台 =====
const CAM_POLL_MS=2000;
let camState=null,camBusy=false,lastIntervalEdit=0;
let camMode='stream',camPollTimer=null,camLastFrameAge=null;
function camFmt(s){const d=new Date(s);if(isNaN(d))return '';return String(d.getHours()).padStart(2,'0')+':'+String(d.getMinutes()).padStart(2,'0')+':'+String(d.getSeconds()).padStart(2,'0')}
function camFrameURL(side){return '/gallery/api/camera/stream?side='+side+'&t='+Date.now()}
function camApplyLive(){
if(!camState)return;
const side=camState.settings.cameraSide||'back';
const running=camState.settings.viewRequested&&camState.online&&camState.status.appForeground&&camState.status.cameraState==='running';
const stage=document.getElementById('camLiveStage'),img=document.getElementById('camLiveImg'),tag=document.getElementById('camLiveTag'),meta=document.getElementById('camLiveMeta');
if(!stage)return;
if(!running){
stage.classList.remove('live');img.classList.remove('show');img.removeAttribute('src');
if(camPollTimer){clearInterval(camPollTimer);camPollTimer=null}
document.getElementById('camLivePlaceholder').style.display='block';
tag.textContent=(side==='front'?'前置':'后置')+' · 未连接';
meta.textContent=!camState.online?'手机 App 未连接':(!camState.status.appForeground?'App 在后台，无法查看':(!camState.settings.viewRequested?'未开始查看':'摄像头未就绪'));
return;
}
document.getElementById('camLivePlaceholder').style.display='none';
tag.textContent=(side==='front'?'前置':'后置')+' · 实时';
stage.classList.add('live');img.classList.add('show');
if(camMode==='stream'){
if(camPollTimer){clearInterval(camPollTimer);camPollTimer=null}
const url=camFrameURL(side);if(img.getAttribute('src')!==url)img.src=url;
meta.textContent='MJPEG 视频流 · 约每秒刷新 · 画面仅存内存';
}else{
img.removeAttribute('src');
if(!camPollTimer){const pull=()=>{img.src='/gallery/api/camera/frame?side='+side+'&t='+Date.now()};pull();camPollTimer=setInterval(pull,Math.max(250,Number(camState.live.frameIntervalMs)||1000))}
meta.textContent='快照轮询 · 每 '+(camState.live.frameIntervalMs||1000)+' 毫秒刷新 · 画面仅存内存';
}
}
function camSetMode(mode){camMode=mode;document.getElementById('camModeStream').className=mode==='stream'?'sel':'';document.getElementById('camModePoll').className=mode==='poll'?'sel':'';camApplyLive()}
async function camSaveLiveSettings(){
const ms=Number(document.getElementById('camFrameInterval').value),q=Number(document.getElementById('camQuality').value);
if(!Number.isInteger(ms)||ms<250||ms>10000){alert('刷新间隔需在 250 到 10000 毫秒');return}
if(!Number.isFinite(q)||q<0.2||q>1){alert('画质需在 0.2 到 1 之间');return}
await camControl({frameIntervalMs:ms,jpegQuality:q})}
async function camRefresh(){
if(!authed||camBusy)return;camBusy=true;
try{
const d=await api('/gallery/api/camera/state');camState=d;
const dot=document.getElementById('camDot'),desc=document.getElementById('camDesc'),status=document.getElementById('camStatus');
if(!dot){camBusy=false;return}
dot.className='dot'+(d.settings.viewRequested?(d.online?' live':''):(d.online?' on':''));
if(!d.online){desc.textContent='手机 App 当前未连接或不在前台'}
else if(d.settings.viewRequested&&!d.status.appForeground){desc.textContent='手机已连接，但 App 在后台，暂无法查看'}
else if(d.settings.viewRequested&&d.status.cameraState==='running'){desc.textContent='已连接，摄像头工作中'}
else if(d.settings.viewRequested){desc.textContent='已下发查看指令，等待手机响应…'}
else{desc.textContent='手机在线，摄像头当前未占用'}
const permMap={authorized:'已授权',denied:'已拒绝',restricted:'受限',unknown:'未知'};
status.textContent='设备：'+(d.status.deviceName||'未知')
+' · 在线：'+(d.online?'是':'否')
+' · App前台：'+(d.status.appForeground?'是':'否')
+' · 相机权限：'+(permMap[d.status.permissionState]||d.status.permissionState)
+' · 摄像头：'+(d.status.cameraState==='running'?('工作中('+(d.status.cameraSide==='front'?'前置':'后置')+')'):'已关闭')
+' · 拍照间隔：'+d.settings.intervalSeconds+'秒'
+' · 实时间隔：'+(d.live.frameIntervalMs||1000)+'毫秒'
+' · 最近心跳：'+(d.status.lastHeartbeatAt?camFmt(d.status.lastHeartbeatAt):'—');
const inp=document.getElementById('camInterval');if(document.activeElement!==inp&&Date.now()-lastIntervalEdit>3000)inp.value=d.settings.intervalSeconds;
const fi=document.getElementById('camFrameInterval');if(fi&&document.activeElement!==fi)fi.value=d.live.frameIntervalMs||1000;
const q=document.getElementById('camQuality');if(q&&document.activeElement!==q)q.value=d.live.jpegQuality||0.5;
document.getElementById('camFront').checked=d.settings.captureFront;
document.getElementById('camBack').checked=d.settings.captureBack;
document.getElementById('camSideBack').className=d.settings.cameraSide==='back'?'sel':'';
document.getElementById('camSideFront').className=d.settings.cameraSide==='front'?'sel':'';
camApplyLive();
const caps=document.getElementById('camCaps');caps.innerHTML='';
if(!d.captures||d.captures.length===0){caps.innerHTML='<div class="cam-empty">暂无采集照片。开始查看后，会按间隔自动拍摄前后摄像头并标注时间。</div>'}
else for(const c of d.captures){
const box=document.createElement('div');box.className='cam-cap';
if(c.mediaId){const img=document.createElement('img');img.src='/gallery/api/media/'+c.mediaId;img.loading='lazy';img.onclick=()=>openBoxById(c.mediaId);box.appendChild(img)}
else{const ph=document.createElement('img');ph.src='data:image/svg+xml;charset=utf-8,'+encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="92" height="92"><rect width="92" height="92" fill="#e5e5ea"/></svg>');box.appendChild(ph)}
const s=document.createElement('div');s.className='s';s.textContent=c.cameraSide==='front'?'前置':'后置';
const t=document.createElement('div');t.className='t';t.textContent=camFmt(c.capturedAt);
box.appendChild(s);box.appendChild(t);caps.appendChild(box)}
}catch(e){}camBusy=false}
async function camControl(patch){
try{const r=await fetch('/gallery/api/camera/control',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(patch)});if(!r.ok)throw new Error('HTTP '+r.status);await camRefresh()}catch(e){alert('控制失败：'+e.message)}}
async function camSaveInterval(){
const v=Number(document.getElementById('camInterval').value);lastIntervalEdit=Date.now();
if(!Number.isInteger(v)||v<10||v>3600){alert('间隔需在 10 到 3600 秒之间');return}
await camControl({intervalSeconds:v})}
function openBoxById(id){
const it=items.find(x=>x.id===id)||{id:id,fileName:'摄像头采集',mediaType:'photo',capturedAt:new Date().toISOString()};openBox(it)}
async function logout(){stopPolling();await fetch('/gallery/logout',{method:'POST'});location.href='/gallery/login'}
document.addEventListener('keydown',e=>{if(e.key==='Escape')closeBox()});
document.addEventListener('visibilitychange',()=>{if(!document.hidden&&authed&&!unauthorized)refresh(false)});
if(authed){
refresh(true).then(()=>{if(!unauthorized&&!timer)timer=setInterval(()=>{if(!document.hidden&&!busy)refresh(false)},POLL_MS)});
devRefresh();setInterval(()=>{if(!document.hidden)devRefresh()},3000);
camRefresh();setInterval(()=>{if(!document.hidden)camRefresh()},CAM_POLL_MS);
document.getElementById('camInterval').addEventListener('change',()=>{lastIntervalEdit=Date.now()});
}
</script></body></html>`;
}
