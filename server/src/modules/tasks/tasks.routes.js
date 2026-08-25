import { Router } from 'express';
import { asyncHandler } from '../../middleware/asyncHandler.js';
import { requireAuth } from '../../middleware/requireAuth.js';
import * as tasksController from './tasks.controller.js';

export const tasksRouter = Router();
tasksRouter.use(requireAuth);

tasksRouter.get('/', asyncHandler(tasksController.listMyTasks));
tasksRouter.get('/:taskId', asyncHandler(tasksController.getTask));
tasksRouter.patch('/:taskId/progress', asyncHandler(tasksController.updateProgress));
tasksRouter.post('/:taskId/comments', asyncHandler(tasksController.addComment));
tasksRouter.post('/:taskId/extension-requests', asyncHandler(tasksController.requestExtension));
