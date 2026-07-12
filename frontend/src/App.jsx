import { AlertCircle, CheckCircle2 } from "lucide-react";
import { useEffect, useState } from "react";
import { DatabaseSection } from "./components/Database";
import { UploadSection } from "./components/Upload";
import { FeedbackSection } from "./components/Feedback";

function App() {
  const [fileRecords, setFileRecords] = useState([]);
  const [isLoadingFiles, setIsLoadingFiles] = useState(true);
  const [feedback, setFeedback] = useState({ type: "", message: "" });

  const fetchFileRecords = async () => {
    setIsLoadingFiles(true);
    try {
      const res = await fetch("/api/files");
      const data = await res.json();
      console.log("File Record:", data);
      setFileRecords(data);
    } catch (err) {
      setFeedback({ type: "error", message: "Failed to connect to database." });
    }
    setIsLoadingFiles(false);
  };

  useEffect(() => {
    fetchFileRecords();
  }, []);

  return (
    <div className="min-h-screen p-8 max-w-3xl mx-auto font-sans">
      {/* Header */}
      <header className="mb-10 text-center">
        <h1 className="text-4xl font-extrabold text-slate-900 tracking-tight mb-2">
          Data Persistence Hub
        </h1>
        <p className="text-slate-500 text-lg">
          Learning Docker volumes with a practical file upload/download.
        </p>
      </header>
      {/* Global Feedback Toast */}
      <FeedbackSection feedback={feedback} />

      {/* Changed to flex-col for a vertical layout */}
      <div className="flex flex-col gap-8">
        {/* Upload Card */}
        <UploadSection
          setFeedback={setFeedback}
          fetchFileRecords={fetchFileRecords}
        />

        {/* Database Records Card */}
        <DatabaseSection
          setFeedback={setFeedback}
          fileRecords={fileRecords}
          fetchFileRecords={fetchFileRecords}
          isLoadingFiles={isLoadingFiles}
        />
      </div>
    </div>
  );
}

export default App;
