import * as circularsService from './circulars.service.js';

export const listCirculars = async (req, res) => {
  res.json(
    await circularsService.listCirculars(req.userId, {
      regulatorCode: req.query.regulatorCode,
      dept: req.query.dept,
      fromDate: req.query.fromDate,
      toDate: req.query.toDate,
      q: req.query.q,
      limit: req.query.limit
    })
  );
};
