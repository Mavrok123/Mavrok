import { Router } from 'express';
import { asyncHandler } from '../../middleware/asyncHandler.js';
import { requireAuth } from '../../middleware/requireAuth.js';
import * as deadlinesController from './deadlines.controller.js';

export const deadlinesRouter = Router();
deadlinesRouter.use(requireAuth);

deadlinesRouter.get('/', asyncHandler(deadlinesController.listDeadlines));
