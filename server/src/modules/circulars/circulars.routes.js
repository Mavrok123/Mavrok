import { Router } from 'express';
import { asyncHandler } from '../../middleware/asyncHandler.js';
import { requireAuth } from '../../middleware/requireAuth.js';
import * as circularsController from './circulars.controller.js';

export const circularsRouter = Router();
circularsRouter.use(requireAuth);

circularsRouter.get('/', asyncHandler(circularsController.listCirculars));
