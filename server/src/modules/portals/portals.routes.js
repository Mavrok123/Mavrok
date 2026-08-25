import { Router } from 'express';
import { asyncHandler } from '../../middleware/asyncHandler.js';
import { requireAuth } from '../../middleware/requireAuth.js';
import * as portalsController from './portals.controller.js';

export const portalsRouter = Router();

portalsRouter.get('/me', requireAuth, asyncHandler(portalsController.myPortals));
