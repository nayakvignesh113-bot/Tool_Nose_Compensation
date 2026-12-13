# Copy to key.py (git-ignored) and fill in. lesson.py reads it to write supabase/answers.sql.
# One entry per question id in lesson.py. "fb" is the feedback for each WRONG option (kept in the
# database for the dashboard; students are told only right or wrong).
KEY = {
 "q1": {"answer": "a", "why": "Explanation of the correct answer.",
        "fb": {"b": "Why b is wrong.", "c": "Why c is wrong.", "d": "Why d is wrong."}},
 # "q2": {...}, ... up to "q8"
}
