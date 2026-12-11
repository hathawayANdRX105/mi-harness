-- Harness owns local provider profiles and model capabilities.
-- API keys remain in this user-owned 0600 SQLite file and never leave profile writes.
CREATE TABLE IF NOT EXISTS harness_profiles (
    profile_key TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    channel_type TEXT NOT NULL,
    base_url TEXT NOT NULL,
    keys_json TEXT NOT NULL DEFAULT '[]',
    headers_json TEXT NOT NULL DEFAULT '{}',
    icon TEXT NOT NULL DEFAULT '',
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS harness_models (
    profile_key TEXT NOT NULL REFERENCES harness_profiles(profile_key) ON DELETE CASCADE,
    model TEXT NOT NULL,
    alias TEXT NOT NULL DEFAULT '',
    context_window INTEGER NOT NULL DEFAULT 128000,
    output_max INTEGER NOT NULL DEFAULT 0,
    efforts_json TEXT NOT NULL DEFAULT '["low"]',
    supports_text INTEGER NOT NULL DEFAULT 1,
    supports_vision INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (profile_key, model)
);

CREATE TABLE IF NOT EXISTS harness_selection (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    profile_key TEXT NOT NULL DEFAULT '',
    model TEXT NOT NULL DEFAULT '',
    thinking TEXT NOT NULL DEFAULT 'off',
    updated_at INTEGER NOT NULL
);
