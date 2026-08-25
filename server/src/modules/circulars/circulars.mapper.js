// Maps a single raw item from NSE's /api/circulars response onto the columns
// of the `circulars` table. See nseClient.js for a sample raw item.
export function mapNseCircular(item, { regulatorId, sourceId }) {
  const issueDate = `${item.cirDate.slice(0, 4)}-${item.cirDate.slice(4, 6)}-${item.cirDate.slice(6, 8)}`;
  const title = item.sub?.trim() || item.circFilename;
  const circularType = /master circular/i.test(title) ? 'master_circular' : 'circular';

  return {
    regulatorId,
    sourceId,
    circularNumber: item.circDisplayNo || null,
    title,
    circularType,
    issueDate,
    sourceUrl: item.circFilelink,
    externalSourceKey: item.circFilename,
    metadata: {
      circCategory: item.circCategory ?? null,
      circDepartment: item.circDepartment ?? null,
      fileDept: item.fileDept ?? null,
      fileExt: item.fileExt ?? null,
      circFileSize: item.circFileSize ?? null,
      circNumber: item.circNumber ?? null
    }
  };
}
