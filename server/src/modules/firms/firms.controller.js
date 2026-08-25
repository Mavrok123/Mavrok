import * as firmsService from './firms.service.js';

export const listFirms = async (req, res) => {
  res.json(await firmsService.listFirms(req.userId));
};

export const getFirm = async (req, res) => {
  res.json(await firmsService.getFirm(req.userId, req.params.firmId));
};

export const verifyFirm = async (req, res) => {
  res.json(await firmsService.verifyFirm(req.userId, req.params.firmId));
};
