import * as deadlinesService from './deadlines.service.js';

export const listDeadlines = async (req, res) => {
  res.json(await deadlinesService.listDeadlines(req.userId, { firmId: req.query.firmId }));
};
