import {
  GetObjectCommand,
  DeleteObjectCommand,
  ListObjectsV2Command,
} from "@aws-sdk/client-s3";

import { Upload } from "@aws-sdk/lib-storage";

/**
 * Upload file to S3/MinIO
 */
export async function uploadToS3({ s3, bucket, file }) {
  const upload = new Upload({
    client: s3,

    params: {
      Bucket: bucket,
      Key: file.originalname,
      Body: file.buffer,
      ContentType: file.mimetype,
    },
  });

  await upload.done();

  return file.originalname;
}

/**
 * Download file from S3/MinIO
 */
export async function downloadFromS3({ s3, bucket, filename }) {
  const response = await s3.send(
    new GetObjectCommand({
      Bucket: bucket,
      Key: filename,
    }),
  );

  return response;
}

/**
 * Delete file from S3/MinIO
 */
export async function deleteFromS3({ s3, bucket, filename }) {
  await s3.send(
    new DeleteObjectCommand({
      Bucket: bucket,
      Key: filename,
    }),
  );
}

/**
 * List files in bucket
 */
export async function listS3Objects({ s3, bucket }) {
  const response = await s3.send(
    new ListObjectsV2Command({
      Bucket: bucket,
    }),
  );

  return response.Contents || [];
}
