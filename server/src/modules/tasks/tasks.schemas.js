import { z } from 'zod';

export const listTasksQuerySchema = z.object({
  status: z.enum(['todo', 'in_progress', 'blocked', 'in_review', 'completed', 'cancelled']).optional()
});

export const updateProgressSchema = z.object({
  progressPercent: z.number().int().min(0).max(100).optional(),
  status: z.enum(['todo', 'in_progress', 'blocked', 'in_review', 'completed', 'cancelled']).optional()
}).refine((v) => v.progressPercent !== undefined || v.status !== undefined, {
  message: 'Provide progressPercent and/or status.'
});

export const addCommentSchema = z.object({
  body: z.string().trim().min(1).max(4000),
  internalOnly: z.boolean().optional()
});

export const requestExtensionSchema = z.object({
  requestedDueAt: z.string().datetime(),
  reason: z.string().trim().min(1).max(1000)
});
