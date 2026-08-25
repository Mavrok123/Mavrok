import * as authService from './auth.service.js';
import {
  forgotPasswordSchema,
  loginSchema,
  refreshSchema,
  resetPasswordSchema,
  signupCompleteSchema,
  signupStartSchema,
  signupVerifySchema
} from './auth.schemas.js';

function meta(req) {
  return { ipAddress: req.ip, userAgent: req.headers['user-agent'] ?? null };
}

export const signupStart = async (req, res) => {
  const input = signupStartSchema.parse(req.body);
  res.json(await authService.startSignup(input));
};

export const signupVerify = async (req, res) => {
  const input = signupVerifySchema.parse(req.body);
  res.json(await authService.verifySignupOtp(input));
};

export const signupComplete = async (req, res) => {
  const input = signupCompleteSchema.parse(req.body);
  res.status(201).json(await authService.completeSignup(input, meta(req)));
};

export const login = async (req, res) => {
  const input = loginSchema.parse(req.body);
  res.json(await authService.login(input, meta(req)));
};

export const refresh = async (req, res) => {
  const input = refreshSchema.parse(req.body);
  res.json(await authService.refresh(input, meta(req)));
};

export const logout = async (req, res) => {
  const input = refreshSchema.parse(req.body);
  res.json(await authService.logout(input));
};

export const forgotPassword = async (req, res) => {
  const input = forgotPasswordSchema.parse(req.body);
  res.json(await authService.forgotPassword(input));
};

export const resetPassword = async (req, res) => {
  const input = resetPasswordSchema.parse(req.body);
  res.json(await authService.resetPassword(input));
};

export const me = async (req, res) => {
  res.json(await authService.getMe(req.userId));
};
