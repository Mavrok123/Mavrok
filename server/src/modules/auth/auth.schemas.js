import { z } from 'zod';

export const signupStartSchema = z.object({
  email: z.string().trim().toLowerCase().email()
});

export const signupVerifySchema = z.object({
  email: z.string().trim().toLowerCase().email(),
  code: z.string().length(6)
});

export const signupCompleteSchema = z.object({
  email: z.string().trim().toLowerCase().email(),
  fullName: z.string().trim().min(1).max(200),
  phone: z.string().trim().max(30).optional(),
  companyName: z.string().trim().min(1).max(200),
  entityTypeCode: z.string().trim().min(1),
  licenceNo: z.string().trim().max(100).optional(),
  password: z.string().min(8).max(200)
});

export const loginSchema = z.object({
  email: z.string().trim().toLowerCase().email(),
  password: z.string().min(1)
});

export const refreshSchema = z.object({
  refreshToken: z.string().min(1)
});

export const forgotPasswordSchema = z.object({
  email: z.string().trim().toLowerCase().email()
});

export const resetPasswordSchema = z.object({
  email: z.string().trim().toLowerCase().email(),
  code: z.string().length(6),
  newPassword: z.string().min(8).max(200)
});
