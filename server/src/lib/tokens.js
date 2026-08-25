import crypto from 'node:crypto';
import jwt from 'jsonwebtoken';
import { config } from '../config.js';

// Short-lived, stateless — proves who the caller is on every request.
export function signAccessToken(userId) {
  return jwt.sign({ sub: userId }, config.jwt.accessSecret, { expiresIn: config.jwt.accessTtl });
}

export function verifyAccessToken(token) {
  const payload = jwt.verify(token, config.jwt.accessSecret);
  return payload.sub;
}

// Long-lived, stateful — the raw value goes to the client once and is never
// stored; only its hash lives in user_sessions.refresh_token_hash, so a leaked
// database backup doesn't hand out usable sessions.
export function generateOpaqueToken() {
  return crypto.randomBytes(48).toString('hex');
}

export function hashToken(raw) {
  return crypto.createHash('sha256').update(raw).digest('hex');
}

// 6-digit OTP for email verification / login / password reset (verification_codes).
export function generateOtp() {
  return String(crypto.randomInt(0, 1_000_000)).padStart(6, '0');
}

export function refreshTokenExpiry() {
  return new Date(Date.now() + config.jwt.refreshTtlDays * 24 * 60 * 60 * 1000);
}
