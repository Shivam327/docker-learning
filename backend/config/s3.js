// config/s3.js

import { S3Client } from "@aws-sdk/client-s3";

export default function createS3(secrets) {
  const bucketName = process.env.S3_BUCKET || "uploads";

  const s3 = new S3Client({
    region: "us-east-1",

    endpoint: process.env.S3_ENDPOINT,

    credentials: {
      accessKeyId: secrets.S3_ACCESS_KEY,

      secretAccessKey: secrets.S3_SECRET_KEY,
    },

    forcePathStyle: true,
  });

  return { s3, bucketName };
}
