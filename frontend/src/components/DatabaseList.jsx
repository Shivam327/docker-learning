import { Download } from "lucide-react";

export function DatabaseList({ record, setFeedback }) {
  const handleDownload = async (filename, storageType) => {
    setFeedback({ type: "", message: "" });

    try {
      const res = await fetch(
        `/api/files/download/${filename}?storageType=${storageType}`,
      );

      if (res.ok) {
        const blob = await res.blob();
        const url = window.URL.createObjectURL(blob);
        const a = document.createElement("a");
        a.href = url;
        a.download = filename;
        a.click();
      } else {
        const errorData = await res.json();
        setFeedback({
          type: "error",
          message: `Missing: ${errorData.error}`,
        });
      }
    } catch (err) {
      setFeedback({
        type: "error",
        message: "Network error during download.",
      });
    }
  };

  return (
    <>
      <div className="flex flex-col min-w-0">
        <div className="flex items-center gap-2">
          <span className="font-semibold text-slate-700 truncate">
            <span className="text-slate-400 mr-2">#{record.id}</span>
            {record.filename}
          </span>

          {/* Type Badge */}
          <span
            className={`text-[10px] uppercase px-1.5 py-0.5 rounded-full font-bold border ${
              record.storage_provider === "s3"
                ? "bg-blue-50 text-blue-600 border-blue-200"
                : "bg-emerald-50 text-emerald-600 border-emerald-200"
            }`}
          >
            {record.storage_provider}
          </span>
        </div>

        <span className="text-xs text-slate-400 mt-1">
          Uploaded: {new Date(record.created_at).toLocaleString()}
        </span>
      </div>
      <button
        onClick={() => handleDownload(record.filename, record.type)}
        className="text-sm px-4 py-2 bg-white border border-slate-200 shadow-sm text-slate-600 rounded-md hover:bg-slate-50 hover:text-blue-600 transition-colors flex items-center gap-1 shrink-0 opacity-100 sm:opacity-0 sm:group-hover:opacity-100 focus:opacity-100"
      >
        <Download className="w-4 h-4" />
        Download
      </button>
    </>
  );
}
