import * as tasksService from './tasks.service.js';
import { addCommentSchema, listTasksQuerySchema, requestExtensionSchema, updateProgressSchema } from './tasks.schemas.js';

export const listMyTasks = async (req, res) => {
  const query = listTasksQuerySchema.parse(req.query);
  res.json(await tasksService.listMyTasks(req.userId, query));
};

export const getTask = async (req, res) => {
  res.json(await tasksService.getTask(req.userId, req.params.taskId));
};

export const updateProgress = async (req, res) => {
  const input = updateProgressSchema.parse(req.body);
  res.json(await tasksService.updateTaskProgress(req.userId, req.params.taskId, input));
};

export const addComment = async (req, res) => {
  const input = addCommentSchema.parse(req.body);
  res.status(201).json(await tasksService.addComment(req.userId, req.params.taskId, input));
};

export const requestExtension = async (req, res) => {
  const input = requestExtensionSchema.parse(req.body);
  res.status(201).json(await tasksService.requestExtension(req.userId, req.params.taskId, input));
};
