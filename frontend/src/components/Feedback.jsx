import { AlertCircle, CheckCircle2 } from "lucide-react";

export function FeedbackSection({ feedback }) {
  return (
    <>
      {feedback.message && (
        <div
          className={`mb-6 p-4 rounded-lg flex items-center gap-3 ${
            feedback.type === "error"
              ? "bg-red-50 text-red-700 border border-red-200"
              : "bg-green-50 text-green-700 border border-green-200"
          }`}
        >
          {feedback.type === "error" ? (
            <AlertCircle className="w-5 h-5" />
          ) : (
            <CheckCircle2 className="w-5 h-5" />
          )}
          <span className="font-medium">{feedback.message}</span>
        </div>
      )}
    </>
  );
}
