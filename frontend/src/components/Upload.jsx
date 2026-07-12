import { AlertCircle, CheckCircle2, UploadCloud } from "lucide-react";
import { useEffect, useState } from "react";

export function UploadSection({ setFeedback, fetchFileRecords }) {
  const [storageType, setStorageType] = useState("s3");
  const [isUploading, setIsUploading] = useState(false);
  const [selectedFile, setSelectedFile] = useState(null);

  const handleFileUpload = async () => {
    if (!selectedFile) return;
    setIsUploading(true);
    setFeedback({ type: "", message: "" });

    const formData = new FormData();
    formData.append("file", selectedFile);
    formData.append("storageType", storageType);

    try {
      const res = await fetch("/api/upload", {
        method: "POST",
        body: formData,
      });

      if (res.ok) {
        setFeedback({
          type: "success",
          message: "File uploaded successfully!",
        });
        setSelectedFile(null);
        document.getElementById("file-input").value = "";
        fetchFileRecords();
      } else {
        throw new Error("Upload failed");
      }
    } catch (err) {
      setFeedback({
        type: "error",
        message: "Upload failed. Is the backend running?",
      });
    }
    setIsUploading(false);
  };

  return (
    <div className="bg-white p-8 rounded-2xl shadow-sm border border-slate-200">
      <div className="flex items-center gap-3 mb-6">
        <div className="p-3 bg-blue-100 text-blue-600 rounded-lg">
          <UploadCloud className="w-6 h-6" />
        </div>
        <h2 className="text-xl font-bold text-slate-800">Upload File</h2>
      </div>

      <p className="text-slate-500 mb-6 text-sm">
        This saves the physical file to the container's volume and writes a
        record of it to the Postgres database.
      </p>
      <div className="space-y-4">
        {/* Unified Upload Toolbar */}
        <div className="flex flex-col md:flex-row items-center justify-between p-2 bg-slate-50 border border-slate-200 rounded-lg">
          {/* Left Side: File Input */}
          <div className="w-full md:w-auto flex-1 md:pr-2 p-2 bg-slate-50 border border-slate-200 rounded-lg">
            <input
              id="file-input"
              type="file"
              onChange={(e) => setSelectedFile(e.target.files[0])}
              className="block w-full text-sm text-slate-600 file:mr-4 file:py-2 file:px-4 file:rounded-md file:border-0 file:text-sm file:font-semibold file:bg-white file:text-blue-700 file:shadow-sm hover:file:bg-blue-50 transition-colors cursor-pointer focus:outline-none"
            />
          </div>

          {/* The Divider (|) - Responsive */}
          <div className="w-full md:w-px h-px md:h-8 bg-slate-200 md:bg-slate-300 my-2 md:my-0 md:mx-2"></div>

          {/* Right Side: Storage Toggle */}
          <div className="flex items-center justify-between md:justify-end gap-3 shrink-0 w-full md:w-auto md:pl-2 p-2 bg-slate-50 border border-slate-200 rounded-lg">
            <span className="text-sm font-medium text-slate-600 pl-1 md:pl-0">
              Destination:
            </span>
            <div className="inline-flex bg-slate-200/70 p-1 rounded-md">
              <button
                type="button"
                onClick={() => setStorageType("local")}
                className={`px-4 py-1.5 text-xs font-bold rounded transition-all ${
                  storageType === "local"
                    ? "bg-white text-blue-700 shadow-sm"
                    : "text-slate-600 hover:text-slate-900"
                }`}
              >
                Local Disk
              </button>
              <button
                type="button"
                onClick={() => setStorageType("s3")}
                className={`px-4 py-1.5 text-xs font-bold rounded transition-all ${
                  storageType === "s3"
                    ? "bg-blue-600 text-white shadow-sm"
                    : "text-slate-600 hover:text-slate-900"
                }`}
              >
                Cloud S3
              </button>
            </div>
          </div>
        </div>

        {/* Upload Button */}
        <button
          onClick={handleFileUpload}
          disabled={!selectedFile || isUploading}
          className="w-full py-3 px-4 bg-blue-600 hover:bg-blue-700 disabled:bg-slate-300 disabled:cursor-not-allowed text-white font-semibold rounded-lg transition-colors flex justify-center items-center gap-2 shadow-sm"
        >
          {isUploading ? (
            <span className="animate-pulse">Uploading...</span>
          ) : (
            <>Upload to Server</>
          )}
        </button>
      </div>
    </div>
  );
}
