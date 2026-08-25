import * as portalsService from './portals.service.js';

export const myPortals = async (req, res) => {
  res.json(await portalsService.getMyPortals(req.userId));
};
