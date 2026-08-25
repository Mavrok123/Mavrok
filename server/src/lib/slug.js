import crypto from 'node:crypto';

export function slugify(name) {
  const base = name
    .toLowerCase()
    .trim()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-+|-+$/g, '');
  return `${base || 'firm'}-${crypto.randomBytes(3).toString('hex')}`;
}
