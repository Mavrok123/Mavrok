import express from 'express';
import cors from 'cors';
import helmet from 'helmet';
import morgan from 'morgan';
import { config } from './config.js';
import { errorHandler } from './middleware/errorHandler.js';
import { authRouter } from './modules/auth/auth.routes.js';
import { portalsRouter } from './modules/portals/portals.routes.js';
import { firmsRouter } from './modules/firms/firms.routes.js';
import { tasksRouter } from './modules/tasks/tasks.routes.js';
import { deadlinesRouter } from './modules/deadlines/deadlines.routes.js';
import { circularsRouter } from './modules/circulars/circulars.routes.js';

export const app = express();

app.use(helmet());
app.use(cors({ origin: config.corsOrigins.length ? config.corsOrigins : false, credentials: true }));
app.use(express.json());
app.use(morgan(config.env === 'production' ? 'combined' : 'dev'));

app.get('/health', (req, res) => res.json({ ok: true }));

app.use('/auth', authRouter);
app.use('/portals', portalsRouter);
app.use('/firms', firmsRouter);
app.use('/tasks', tasksRouter);
app.use('/deadlines', deadlinesRouter);
app.use('/circulars', circularsRouter);

app.use((req, res) => res.status(404).json({ error: 'Not found' }));
app.use(errorHandler);
