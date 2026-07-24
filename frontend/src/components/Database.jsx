import { Database, Trash2 } from "lucide-react";
import { useEffect, useState } from "react";
import { DatabaseList } from "./databaseList";

export function DatabaseSection({
  setFeedback,
  fileRecords,
  fetchFileRecords,
  isLoadingFiles,
}) {
  const [isResetting, setIsResetting] = useState(false);

  const handleReset = async () => {
    if (
      !window.confirm(
        "Are you sure? This will wipe the database and delete all physical files.",
      )
    )
      return;

    setIsResetting(true);
    setFeedback({ type: "", message: "" });

    try {
      const res = await fetch("/api/reset", { method: "DELETE" });
      if (res.ok) {
        setFeedback({ type: "success", message: "System completely reset." });
        fetchFileRecords(); // Will fetch the now-empty list
      } else {
        throw new Error("Reset failed");
      }
    } catch (err) {
      setFeedback({ type: "error", message: "Failed to reset data." });
    }
    setIsResetting(false);
  };

  useEffect(() => {
    console.log("fileRecords updated", fileRecords);
  }, [fileRecords]);

  return (
    <div className="bg-white p-8 rounded-2xl shadow-sm border border-slate-200">
      <div className="flex items-center justify-between mb-6">
        <div className="flex items-center gap-3">
          <div className="p-3 bg-emerald-100 text-emerald-600 rounded-lg">
            <Database className="w-6 h-6" />
          </div>
          <h2 className="text-xl font-bold text-slate-800">Database Records</h2>
        </div>

        {/* New Reset Button */}
        <button
          onClick={handleReset}
          disabled={isResetting || fileRecords.length === 0}
          className="flex items-center gap-1.5 text-sm font-semibold text-red-500 hover:text-red-600 disabled:opacity-50 disabled:cursor-not-allowed transition-colors bg-red-50 px-3 py-1.5 rounded-md hover:bg-red-100"
        >
          <Trash2 className="w-4 h-4" />
          {isResetting ? "Resetting..." : "Reset All"}
        </button>
      </div>

      <p className="text-slate-500 mb-6 text-sm">
        These records are pulled from Postgres. If the file volume was lost,
        downloading will trigger an error.
      </p>

      <div className="bg-slate-50 rounded-xl border border-slate-100 overflow-hidden">
        {isLoadingFiles ? (
          <div className="p-8 text-center text-slate-400 animate-pulse font-medium">
            Loading database records...
          </div>
        ) : fileRecords.length === 0 ? (
          <div className="p-8 text-center text-slate-500 font-medium">
            No files in the database yet.
          </div>
        ) : (
          <ul className="divide-y divide-slate-100 max-h-[400px] overflow-y-auto">
            {fileRecords.map((record) => (
              <li
                key={record.id}
                className="p-4 hover:bg-slate-100 transition-colors flex flex-col sm:flex-row sm:items-center justify-between gap-4 group"
              >
                {/* Updated File Info (ID + Name + Type Badge + Date) */}
                <DatabaseList setFeedback={setFeedback} record={record} />
              </li>
            ))}
          </ul>
        )}
      </div>
    </div>
  );
}
