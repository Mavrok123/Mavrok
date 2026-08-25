import { Router } from 'express';
import { asyncHandler } from '../../middleware/asyncHandler.js';
import { requireAuth } from '../../middleware/requireAuth.js';
import * as authController from './auth.controller.js';

export const authRouter = Router();

authRouter.post('/signup/start', asyncHandler(authController.signupStart));
authRouter.post('/signup/verify', asyncHandler(authController.signupVerify));
authRouter.post('/signup/complete', asyncHandler(authController.signupComplete));

authRouter.post('/login', asyncHandler(authController.login));
authRouter.post('/refresh', asyncHandler(authController.refresh));
authRouter.post('/logout', asyncHandler(authController.logout));

authRouter.post('/password/forgot', asyncHandler(authController.forgotPassword));
authRouter.post('/password/reset', asyncHandler(authController.resetPassword));

authRouter.get('/me', requireAuth, asyncHandler(authController.me));
