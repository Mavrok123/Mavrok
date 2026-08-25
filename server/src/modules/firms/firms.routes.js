import { Router } from 'express';
import { asyncHandler } from '../../middleware/asyncHandler.js';
import { requireAuth } from '../../middleware/requireAuth.js';
import * as firmsController from './firms.controller.js';

export const firmsRouter = Router();
firmsRouter.use(requireAuth);

firmsRouter.get('/', asyncHandler(firmsController.listFirms));
firmsRouter.get('/:firmId', asyncHandler(firmsController.getFirm));
firmsRouter.post('/:firmId/verify', asyncHandler(firmsController.verifyFirm));
