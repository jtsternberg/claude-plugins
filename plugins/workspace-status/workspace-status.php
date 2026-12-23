#!/usr/bin/env php
<?php

/**
 * Log status line events to ~/.claude/logs/status_line.json.
 *
 * @param array $input_data The input data from Claude Code
 * @param string $status_line_output The generated status line
 * @param string|null $error_message Optional error message to log
 */
function log_status_line($input_data, $status_line_output, $error_message = null) {
    // Ensure ~/.claude/logs directory exists
    $log_dir = $_SERVER['HOME'] . '/.claude/logs';
    if (!is_dir($log_dir)) {
        mkdir($log_dir, 0755, true);
    }

    $log_file = $log_dir . '/status_line.jsonl';

    // Rolling trim: keep last 500 entries when file exceeds 2MB
    if (file_exists($log_file) && filesize($log_file) > 2 * 1024 * 1024) {
        $lines = file($log_file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES);
        $kept = array_slice($lines, -500);
        file_put_contents($log_file, implode("\n", $kept) . "\n", LOCK_EX);
    }

    // Create log entry
    $log_entry = [
        'timestamp' => date('c'),
        'version' => 'php',
        'input_data' => $input_data,
        'status_line_output' => $status_line_output
    ];

    if ($error_message) {
        $log_entry['error'] = $error_message;
    }

    // Append single JSON line (O(1) memory, no read required)
    file_put_contents($log_file, json_encode($log_entry) . "\n", FILE_APPEND | LOCK_EX);
}

/**
 * Get the current git branch name.
 *
 * @return string|null The branch name or null if not in a git repo
 */
function get_git_branch() {
    $output = null;
    $return_var = null;
    exec('git rev-parse --abbrev-ref HEAD 2>/dev/null', $output, $return_var);

    if ($return_var === 0 && !empty($output)) {
        return trim($output[0]);
    }

    return null;
}

/**
 * Short hostname when Claude Code runs inside an SSH login, else ''.
 * The SSH_* vars are inherited from the login shell, so a tmux/herdr session started over SSH
 * keeps them after detach, and one started locally lacks them when attached over SSH.
 */
function get_ssh_host() {
    if (getenv('SSH_CONNECTION') === false && getenv('SSH_CLIENT') === false && getenv('SSH_TTY') === false) {
        return '';
    }
    return explode('.', (string)gethostname())[0];
}

/**
 * Terminal columns the text occupies, ignoring ANSI escapes.
 */
function visible_width($text) {
    $plain = preg_replace('/\e\[[0-9;:]*m|\e\]8;[^\a\e]*(?:\a|\e\\\\)/', '', $text);
    return function_exists('mb_strwidth') ? mb_strwidth($plain, 'UTF-8') : strlen(utf8_decode($plain));
}

/**
 * Start every slot script: executable files in ~/.config/workspace-status/slots/{line1,line2,below}/.
 * Only the user's own config is read, so a cloned repo cannot run code through the status line.
 *
 * Each script gets a forked supervisor that leads its own process group, so a timeout can kill the
 * script together with its children. The supervisor holds the deadline itself: Claude Code may kill
 * the status line mid-run, and the scripts must still die on time.
 *
 * @param string $input Raw JSON from Claude Code, passed to each script on stdin
 * @return array|null ['deadline' => hrtime ns, 'runs' => [[slot, socket], ...]] or null with no slots
 */
function start_slots($input) {
    $root = ($_SERVER['HOME'] ?? '') . '/.config/workspace-status/slots';
    if (!is_dir($root) || !function_exists('pcntl_fork') || !function_exists('posix_setsid')) {
        return null;
    }

    // The variable is for the tests; the README documents the default.
    $limit_ms = (int)getenv('WORKSPACE_STATUS_SLOT_MS') ?: 300;
    $deadline = hrtime(true) + $limit_ms * 1000000;

    $runs = [];
    foreach (['line1' => 1, 'line2' => 1, 'below' => 3] as $slot => $max_lines) {
        foreach (@scandir("$root/$slot") ?: [] as $name) {
            $file = "$root/$slot/$name";
            if ($name[0] === '.' || !is_file($file) || !is_executable($file)) {
                continue;
            }
            $pair = @stream_socket_pair(STREAM_PF_UNIX, STREAM_SOCK_STREAM, 0);
            $pid = $pair ? @pcntl_fork() : -1;
            if ($pid === 0) {
                // A warning printed here would land in the status line.
                error_reporting(0);
                posix_setsid();
                try {
                    fwrite($pair[1], clean_slot_output(run_slot_script($file, $input, $deadline), $max_lines));
                } catch (Throwable $e) {
                    // Shows nothing, like any other failure.
                }
                // Closing is not enough: a background job left by the script holds a copy of the socket.
                stream_socket_shutdown($pair[1], STREAM_SHUT_RDWR);
                if (hrtime(true) >= $deadline) {
                    posix_kill(-getmypid(), SIGKILL);
                }
                exit(0);
            }
            if ($pid > 0) {
                fclose($pair[1]);
                stream_set_blocking($pair[0], false);
                $runs[] = [$slot, $pair[0]];
            }
        }
    }
    return ['deadline' => $deadline, 'runs' => $runs];
}

/**
 * Run one slot script and return its stdout, or '' if it fails or passes the deadline.
 * Waits for the script to exit, not for its stdout to close, so it may leave a background job.
 */
function run_slot_script($file, $input, $deadline) {
    $proc = proc_open([$file], [['pipe', 'r'], ['pipe', 'w'], ['file', '/dev/null', 'w']], $pipes);
    if (!$proc) {
        return '';
    }
    stream_set_blocking($pipes[0], false);
    stream_set_blocking($pipes[1], false);

    $max_bytes = 65536;
    $out = '';
    while (true) {
        // Checked before the read, so output written just before the exit is still collected.
        $status = proc_get_status($proc);

        if ($pipes[0]) {
            $sent = $input === '' ? false : fwrite($pipes[0], $input);
            if ($sent === false) {
                fclose($pipes[0]);
                $pipes[0] = null;
            } else {
                $input = substr($input, $sent);
            }
        }

        do {
            $chunk = (string)fread($pipes[1], 65536);
            // Past the cap, keep reading so the script can finish, but drop the text.
            $out .= substr($chunk, 0, $max_bytes - strlen($out));
        } while ($chunk !== '' && hrtime(true) < $deadline && ($status['running'] || strlen($out) < $max_bytes));

        if (!$status['running']) {
            return $status['exitcode'] === 0 ? $out : '';
        }
        if (hrtime(true) >= $deadline) {
            return '';
        }
        usleep(1000);
    }
}

/**
 * First $max_lines non-blank lines of a script's output, or ''. Keeps colors and OSC 8 links and
 * drops every other escape sequence and control character, which could move the cursor or clear text.
 */
function clean_slot_output($out, $max_lines) {
    if (function_exists('mb_scrub')) {
        $out = mb_scrub($out, 'UTF-8');
    }
    $link_end = '(?:\a|\e\\\\)';
    $out = preg_replace(
        "/(?:\\e\\[[0-9;:]*m|\\e\\]8;[^\\a\\e\\n]*{$link_end})(*SKIP)(*FAIL)"
        . "|\\e\\[[0-?]*[ -\\/]*[@-~]|\\e\\][^\\a\\e\\n]*{$link_end}?|\\e[ -~]?|[\\x00-\\x08\\x0b-\\x1f\\x7f]/",
        '',
        $out
    );
    $out = str_replace("\t", ' ', (string)$out);

    $lines = [];
    foreach (explode("\n", $out) as $line) {
        if (visible_width(trim($line)) > 0 && count($lines) < $max_lines) {
            $lines[] = rtrim($line);
        }
    }
    $text = implode("\n", $lines);

    // Small enough for a socket buffer, so the supervisor never waits for the status line to read it.
    if (strlen($text) > 4096) {
        return '';
    }
    // Close whatever the script, or the line limit, left open.
    if (strpos($text, "\e]8;") !== false && !preg_match('/\e\]8;[^;\a\e]*;(?:\a|\e\\\\)(?!.*\e\]8;)/s', $text)) {
        $text .= "\e]8;;\e\\";
    }
    if (strpos($text, "\e[") !== false && !preg_match('/\e\[0?m$/', $text)) {
        $text .= "\e[0m";
    }
    return $text;
}

/**
 * Wait for the slot scripts, up to their shared deadline.
 *
 * @param array|null $slots Return value of start_slots()
 * @return array ['line1' => [text, ...], 'line2' => [...], 'below' => [...]] in filename order
 */
function collect_slots($slots) {
    $texts = ['line1' => [], 'line2' => [], 'below' => []];
    if ($slots === null) {
        return $texts;
    }

    // The supervisors enforce the deadline; the margin only covers one that is itself stuck.
    $deadline = $slots['deadline'] + 50 * 1000000;
    $open = array_column($slots['runs'], 1);
    $out = array_fill_keys(array_keys($open), '');
    while ($open) {
        $read = $open;
        $write = $except = null;
        $left_us = max(0, intdiv($deadline - hrtime(true), 1000));
        if (!@stream_select($read, $write, $except, intdiv($left_us, 1000000), $left_us % 1000000)) {
            break;
        }
        foreach ($read as $i => $socket) {
            $out[$i] .= (string)fread($socket, 8192);
            if (feof($socket)) {
                unset($open[$i]);
            }
        }
    }

    foreach ($slots['runs'] as $i => [$slot]) {
        if ($out[$i] !== '') {
            $texts[$slot][] = $out[$i];
        }
    }
    return $texts;
}

/**
 * Render [bg, fg, text] segments (256-color numbers) joined by powerline arrows.
 */
function render_segments($segments) {
    $sep = "\u{E0B0}";
    $out = '';
    $prev = null;
    foreach ($segments as [$bg, $fg, $text]) {
        if ($prev !== null) {
            $out .= "\e[48;5;{$bg}m\e[38;5;{$prev}m{$sep}";
        }
        $out .= "\e[48;5;{$bg}m\e[38;5;{$fg}m {$text} ";
        $prev = $bg;
    }
    if ($prev !== null) {
        $out .= "\e[0m\e[38;5;{$prev}m{$sep}\e[0m";
    }
    return $out;
}

/**
 * Shortest ~/.dirmap.json key whose path is exactly $dir, or '' (no file = no segment).
 */
function get_dirmap_key($dir) {
    $home = $_SERVER['HOME'] ?? '';
    $file = $home . '/.dirmap.json';
    if (!is_readable($file)) {
        return '';
    }
    $map = json_decode((string)file_get_contents($file), true);
    if (!is_array($map)) {
        return '';
    }
    $dir = rtrim($dir, '/');
    $best = '';
    foreach ($map as $key => $path) {
        $key = (string)$key;
        if ($key === '' || !is_string($path)) {
            continue;
        }
        $path = rtrim(preg_replace('#^~#', $home, $path), '/');
        if ($path === $dir && ($best === '' || strlen($key) < strlen($best))) {
            $best = $key;
        }
    }
    return $best;
}

/**
 * ~-relative path, collapsed to first 3 + ‹‹N›› + last 2 segments when over 50 chars.
 */
function get_short_path($dir) {
    $home = $_SERVER['HOME'] ?? '';
    $path = ($home !== '' && strpos($dir, $home) === 0) ? '~' . substr($dir, strlen($home)) : $dir;
    $segs = explode('/', $path);
    $n = count($segs);
    if ($n < 6 || strlen($path) <= 50) {
        return $path;
    }
    return implode('/', array_slice($segs, 0, 3)) . '/‹‹' . ($n - 5) . '››/' . implode('/', array_slice($segs, -2));
}

/**
 * ● for unstaged/untracked changes, ✚ for staged ones, '' when clean.
 */
function get_git_markers() {
    $output = null;
    $return_var = null;
    exec('git status --porcelain 2>/dev/null', $output, $return_var);
    if ($return_var !== 0) {
        return '';
    }
    $unstaged = $staged = false;
    foreach ($output as $line) {
        $x = $line[0] ?? ' ';
        $y = $line[1] ?? ' ';
        if ($x === '?' || ($y !== ' ' && $y !== '')) {
            $unstaged = true;
        }
        if ($x !== ' ' && $x !== '?') {
            $staged = true;
        }
    }
    return ($unstaged ? '●' : '') . ($staged ? '✚' : '');
}

/**
 * Get context usage from transcript file.
 *
 * @param string $transcript_path Path to the session transcript JSONL file
 * @param int $max_context Maximum context window size
 * @return array [context_length, percentage] where context_length is total tokens used
 */
function get_context_usage($transcript_path, $max_context) {
    $baseline = 20000; // System prompt (~3k) + tools (~15k) + memory + overhead

    if (!file_exists($transcript_path)) {
        $pct = (int)(($baseline * 100) / $max_context);
        return [$baseline, $pct, true]; // true = estimate
    }

    $last_usage = null;
    $handle = fopen($transcript_path, 'r');
    if (!$handle) {
        $pct = (int)(($baseline * 100) / $max_context);
        return [$baseline, $pct, true];
    }

    while (($line = fgets($handle)) !== false) {
        $entry = json_decode($line, true);
        if ($entry === null) continue;

        // Skip sidechain and error messages
        if (!empty($entry['isSidechain']) || !empty($entry['isApiErrorMessage'])) {
            continue;
        }

        // Look for messages with usage data
        if (isset($entry['message']['usage'])) {
            $last_usage = $entry['message']['usage'];
        }
    }
    fclose($handle);

    if ($last_usage) {
        $context_length = ($last_usage['input_tokens'] ?? 0)
            + ($last_usage['cache_read_input_tokens'] ?? 0)
            + ($last_usage['cache_creation_input_tokens'] ?? 0);
        $pct = (int)(($context_length * 100) / $max_context);
        $pct = min($pct, 100);
        return [$context_length, $pct, false];
    }

    $pct = (int)(($baseline * 100) / $max_context);
    return [$baseline, $pct, true];
}

/**
 * Generate a visual context bar.
 *
 * @param int $percentage Context usage percentage (0-100)
 * @param bool $is_estimate Whether this is an estimate
 * @param int $max_k Max context in thousands
 * @param array|null $capped ['used_k', 'window_k'] when a smaller compaction window caps the session
 * @return string Formatted context bar with colors
 */
function get_context_bar($percentage, $is_estimate, $max_k, $capped = null) {
    $bar_width = 15;
    $bar = '';

    // Color codes
    $c_accent = "\033[38;5;74m";   // blue
    $c_empty = "\033[38;5;238m";   // dark gray
    $c_marker = "\033[38;5;220m";  // yellow
    $c_reset = "\033[0m";

    // A capped session scales the bar to the model size and marks the compaction window on it.
    $fill_pct = $percentage;
    $marker_cell = -1;
    $partial = '▄';
    if ($capped !== null) {
        $fill_pct = $capped['used_k'] * 100 / $max_k;
        $marker_cell = min($bar_width - 1, (int)($capped['window_k'] * $bar_width / $max_k));
        $partial = '▍';
    }

    for ($i = 0; $i < $bar_width; $i++) {
        if ($i === $marker_cell) {
            $bar .= $c_marker . '│' . $c_reset;
            continue;
        }

        $bar_start = $i * (100 / $bar_width);
        $progress = $fill_pct - $bar_start;

        if ($progress >= 5.3) {
            $bar .= $c_accent . '█' . $c_reset;
        } elseif ($progress >= 2) {
            $bar .= $c_accent . $partial . $c_reset;
        } else {
            $bar .= $c_empty . '░' . $c_reset;
        }
    }

    if ($capped !== null) {
        return $bar . ' ' . getMsg("{$percentage}% ({$capped['used_k']}k/~{$capped['window_k']}k, max {$max_k}k)", 'dark_gray');
    }

    $prefix = $is_estimate ? '~' : '';
    return $bar . ' ' . getMsg("{$prefix}{$percentage}% of {$max_k}k", 'dark_gray');
}

/**
 * Estimate the auto-compact window (in thousands) behind a used_percentage.
 *
 * The payload never reports the window, but used_percentage is its rounded share of the tokens,
 * which bounds it to an interval. The nearest multiple of 10k to the interval's middle wins
 * (windows are set in round numbers); with none inside, the middle rounded to 1k.
 *
 * @param int $tokens Exact tokens in context (total_input_tokens)
 * @param float $pct used_percentage as reported (rounded to a whole number)
 * @param int $max_context Model context size in tokens; the window is capped at it
 * @return int Window in thousands
 */
function estimate_compact_window_k($tokens, $pct, $max_context) {
    $lo = $tokens * 100 / ($pct + 0.5);
    $hi = min($max_context, $tokens * 100 / max($pct - 0.5, 0.01));
    $mid = ($lo + $hi) / 2;

    $best = null;
    for ($w = (int)(ceil($lo / 10000) * 10000); $w <= $hi; $w += 10000) {
        if ($best === null || abs($w - $mid) < abs($best - $mid)) {
            $best = $w;
        }
    }

    return (int)round(($best ?? $mid) / 1000);
}

/**
 * Generate a visual rate limit bar with optional timeline marker.
 *
 * @param string $label Display label (e.g. '5h', '7d')
 * @param int $percentage Usage percentage (0-100)
 * @param int|null $resets_at Unix timestamp when this window resets
 * @param int $window_seconds Duration of the rate limit window in seconds
 * @return string Formatted rate limit bar with colors
 */
function get_rate_limit_bar($label, $percentage, $resets_at = null, $window_seconds = 0) {
    $bar_width = 15;

    $c_accent = "\033[38;5;74m";   // blue
    $c_empty = "\033[38;5;238m";   // dark gray
    $c_marker = "\033[38;5;220m";  // yellow
    $c_reset = "\033[0m";

    // Calculate timeline position (which bar cell the "now" marker falls in)
    $marker_cell = -1;
    if ($resets_at && $window_seconds > 0) {
        $remaining = $resets_at - time();
        $elapsed = $window_seconds - $remaining;
        if ($elapsed >= 0 && $elapsed <= $window_seconds) {
            $time_pct = ($elapsed / $window_seconds) * 100;
            $marker_cell = (int)($time_pct * $bar_width / 100);
            if ($marker_cell >= $bar_width) {
                $marker_cell = $bar_width - 1;
            }
        }
    }

    $bar = '';
    for ($i = 0; $i < $bar_width; $i++) {
        if ($i === $marker_cell) {
            $bar .= $c_marker . '│' . $c_reset;
            continue;
        }

        $bar_start = $i * (100 / $bar_width);
        $progress = $percentage - $bar_start;

        if ($progress >= 5.3) {
            $bar .= $c_accent . '█' . $c_reset;
        } elseif ($progress >= 2) {
            $bar .= $c_accent . '▄' . $c_reset;
        } else {
            $bar .= $c_empty . '░' . $c_reset;
        }
    }

    return getMsg($label . ': ', 'dark_gray') . $bar . ' ' . getMsg("{$percentage}%", 'dark_gray');
}

/**
 * Get the last N messages (user + assistant) from transcript file.
 *
 * @param string $transcript_path Path to the session transcript JSONL file
 * @param int $count Maximum number of messages to return
 * @return array Array of ['role' => 'user'|'assistant', 'text' => string]
 */
function get_recent_messages($transcript_path, $count = 5) {
    if (!file_exists($transcript_path)) {
        return [];
    }

    $handle = fopen($transcript_path, 'r');
    if (!$handle) {
        return [];
    }

    $messages = [];
    while (($line = fgets($handle)) !== false) {
        $entry = json_decode($line, true);
        if ($entry === null) continue;
        if (!empty($entry['isSidechain']) || !empty($entry['isApiErrorMessage'])) continue;

        $type = $entry['type'] ?? '';
        if ($type === 'user') {
            $content = $entry['message']['content'] ?? [];
            $text = '';
            if (is_array($content)) {
                foreach ($content as $block) {
                    if (is_array($block) && ($block['type'] ?? '') === 'text') {
                        $text = $block['text'];
                        break;
                    }
                }
            } elseif (is_string($content)) {
                $text = $content;
            }
            if ($text && strpos($text, '<') !== 0) {
                $messages[] = ['role' => 'user', 'text' => $text];
            }
        } elseif ($type === 'assistant') {
            $content = $entry['message']['content'] ?? [];
            if (is_array($content)) {
                foreach ($content as $block) {
                    if (is_array($block) && ($block['type'] ?? '') === 'text' && !empty($block['text'])) {
                        $messages[] = ['role' => 'assistant', 'text' => $block['text']];
                        break;
                    }
                }
            }
        }
    }
    fclose($handle);

    return array_slice($messages, -$count);
}

/**
 * Compute a stable cache key from a set of messages.
 *
 * @param array $messages Array of ['role', 'text'] pairs
 * @return string MD5 hash of concatenated role:text pairs
 */
function messages_hash($messages) {
    $parts = array_map(fn($m) => $m['role'] . ':' . $m['text'], $messages);
    return md5(implode('|', $parts));
}

/**
 * Read a cached summary for the given hash.
 *
 * @param string $hash Cache key
 * @return string|null Cached summary or null on miss
 */
function get_cached_summary($hash) {
    $file = $_SERVER['HOME'] . '/.claude/logs/ws-summary-' . $hash . '.txt';
    if (file_exists($file)) {
        return trim(file_get_contents($file)) ?: null;
    }
    return null;
}

/**
 * Write a summary to cache and prune old cache files (keep 20 most recent).
 *
 * @param string $hash Cache key
 * @param string $summary Summary text
 */
function save_summary_cache($hash, $summary) {
    $log_dir = $_SERVER['HOME'] . '/.claude/logs';
    if (!is_dir($log_dir)) {
        mkdir($log_dir, 0755, true);
    }

    $file = $log_dir . '/ws-summary-' . $hash . '.txt';
    file_put_contents($file, $summary, LOCK_EX);

    // Prune: keep only the 20 most recently modified cache files
    $pattern = $log_dir . '/ws-summary-*.txt';
    $files = glob($pattern);
    if ($files && count($files) > 20) {
        usort($files, fn($a, $b) => filemtime($a) - filemtime($b));
        $to_delete = array_slice($files, 0, count($files) - 20);
        foreach ($to_delete as $old) {
            @unlink($old);
        }
    }
}

/**
 * Generate a one-line summary of recent messages via Ollama.
 *
 * @param array $messages Array of ['role', 'text'] pairs
 * @param string $model Ollama model name
 * @return string|null Generated summary or null on failure
 */
function generate_summary_via_ollama($messages, $model) {
    $excerpt = '';
    foreach ($messages as $msg) {
        $role = $msg['role'] === 'user' ? 'User' : 'Claude';
        $text = preg_replace('/\s+/', ' ', trim($msg['text']));
        $text = substr($text, 0, 200);
        $excerpt .= "{$role}: {$text}\n";
    }

    $system = 'You summarize coding conversations in 8 words or fewer. Output ONLY the summary — no punctuation at the end, no quotes, no explanation.';
    $user   = "Summarize what's happening:\n\n" . trim($excerpt);

    $payload = json_encode([
        'model'    => $model,
        'stream'   => false,
        // Default 32k ctx roughly doubles resident memory; the prompt is ~1KB.
        'options'  => ['num_ctx' => 2048],
        // Ollama's 5m default holds ~1GB long after work stops; 90s spans typical
        // gaps between messages, so it rarely cold-loads mid-session.
        'keep_alive' => '90s',
        'messages' => [
            ['role' => 'system', 'content' => $system],
            ['role' => 'user',   'content' => $user],
        ],
    ]);

    $ch = curl_init('http://localhost:11434/api/chat');
    curl_setopt_array($ch, [
        CURLOPT_POST           => true,
        CURLOPT_POSTFIELDS     => $payload,
        CURLOPT_RETURNTRANSFER => true,
        CURLOPT_HTTPHEADER     => ['Content-Type: application/json'],
        CURLOPT_TIMEOUT        => 5,
        CURLOPT_CONNECTTIMEOUT => 2,
    ]);

    $response = curl_exec($ch);
    unset($ch);

    if (!$response) {
        return null;
    }

    $data = json_decode($response, true);
    $text = trim($data['message']['content'] ?? '');

    // Small models sometimes echo the multi-line excerpt back instead of
    // summarizing; keep one short line so the status line (and cache) stays sane.
    $first = '';
    foreach (preg_split('/\R/', $text) as $line) {
        if (trim($line) !== '') {
            $first = trim($line);
            break;
        }
    }
    if (mb_strlen($first) > 60) {
        $first = rtrim(mb_substr($first, 0, 59)) . '…';
    }
    return $first !== '' ? $first : null;
}

/**
 * Get an AI-generated summary of recent conversation activity.
 * Returns cached result instantly if messages haven't changed; generates otherwise.
 *
 * @param string $transcript_path Path to the session transcript JSONL file
 * @param string $model Ollama model to use
 * @return string Summary text or fallback placeholder
 */
function get_conversation_summary($transcript_path, $model) {
    $messages = get_recent_messages($transcript_path, 5);
    if (empty($messages)) {
        return '💭 ' . getMsg('No conversation yet', 'dark_gray');
    }

    $hash = messages_hash($messages);
    $cached = get_cached_summary($hash);
    if ($cached !== null) {
        return '💭 ' . getMsg($cached, 'white');
    }

    // Generate — blocks briefly on first render after each new message
    $summary = generate_summary_via_ollama($messages, $model);
    if ($summary) {
        save_summary_cache($hash, $summary);
        return '💭 ' . getMsg($summary, 'white');
    }

    return '💭 ' . getMsg('summarizing...', 'dark_gray');
}

/**
 * Generate the complete status line with model, directory, git, and prompt info.
 *
 * @param array $input_data Input data from Claude Code containing session and workspace info
 * @param array|null $slots Running slot scripts, from start_slots()
 * @return string Formatted status line with ANSI color codes
 */
function generate_status_line($input_data, $slots = null) {
    // Line 1 is drawn as powerline segments; cost and summary trail the last arrow.
    $segments = [];

    $ssh_host = get_ssh_host();
    if ($ssh_host !== '') {
        $segments[] = [51, 236, "@{$ssh_host}"];
    }

    $model_info = $input_data['model'] ?? [];
    $segments[] = [236, 51, $model_info['display_name'] ?? 'Claude'];

    $workspace = $input_data['workspace'] ?? [];
    $current_dir = $workspace['current_dir'] ?? '';
    if ($current_dir) {
        $dirmap_key = get_dirmap_key($current_dir);
        if ($dirmap_key !== '') {
            // The key already locates the dir, so the path only needs its leaf.
            $segments[] = [5, 15, $dirmap_key];
            $segments[] = [4, 0, basename($current_dir)];
        } else {
            $segments[] = [4, 0, get_short_path($current_dir)];
        }
    }

    $git_branch = get_git_branch();
    if ($git_branch) {
        $markers = get_git_markers();
        $segments[] = [$markers === '' ? 2 : 3, 0, "\u{E0A0} {$git_branch}" . ($markers !== '' ? " {$markers}" : '')];
    }

    $parts = [render_segments($segments)];
    // Context bar — prefer native used_percentage, fall back to transcript calculation
    $transcript_path = $input_data['transcript_path'] ?? '';
    $max_context = $input_data['context_window']['context_window_size'] ?? 200000;
    $max_k = (int)($max_context / 1000);
    $capped = null;
    if (isset($input_data['context_window']['used_percentage'])) {
        $pct = (int)$input_data['context_window']['used_percentage'];
        $is_estimate = false;
        // Since v2.1.336 used_percentage is measured against the auto-compact window, which the
        // payload never reports. Tokens are exact, so a percentage that disagrees with
        // tokens / context_window_size means a smaller window is in play; the bar then shows both scales.
        $tokens = (int)($input_data['context_window']['total_input_tokens'] ?? 0);
        if ($tokens > 0 && $max_context > 0
            && abs($tokens * 100 / $max_context - (float)$input_data['context_window']['used_percentage']) > 0.51) {
            $capped = [
                'used_k' => (int)round($tokens / 1000),
                'window_k' => estimate_compact_window_k($tokens, (float)$input_data['context_window']['used_percentage'], $max_context),
            ];
        }
    } else {
        list(, $pct, $is_estimate) = get_context_usage($transcript_path, $max_context);
    }

    // Cost display
    if (isset($input_data['cost']['total_cost_usd'])) {
        $cost = number_format((float)$input_data['cost']['total_cost_usd'], 2);
        $parts[] = getMsg('$' . $cost, 'green');
    }

    // AI summary is opt-in: a resident Ollama model costs ~2GB of RAM.
    $ollama_model = '';
    $config_file = ($_SERVER['HOME'] ?? '') . '/.config/workspace-status/config';
    if (file_exists($config_file)) {
        $cfg = parse_ini_file($config_file) ?: [];
        $ollama_model = trim((string)($cfg['OLLAMA_MODEL'] ?? ''));
    }
    if ($ollama_model !== '') {
        $parts[] = get_conversation_summary($transcript_path, $ollama_model);
    }

    $slot_texts = collect_slots($slots);
    $line1 = implode('  ', array_merge($parts, $slot_texts['line1']));

    // Line 2: context bar + rate limits with visual bars
    $line2_parts = [];
    $line2_parts[] = get_context_bar($pct, $is_estimate, $max_k, $capped);

    if (isset($input_data['rate_limits']['five_hour']['used_percentage'])) {
        $resets_at = $input_data['rate_limits']['five_hour']['resets_at'] ?? null;
        $line2_parts[] = get_rate_limit_bar(
            '5h',
            (int)$input_data['rate_limits']['five_hour']['used_percentage'],
            $resets_at,
            5 * 3600
        );
    }
    if (isset($input_data['rate_limits']['seven_day']['used_percentage'])) {
        $resets_at = $input_data['rate_limits']['seven_day']['resets_at'] ?? null;
        $line2_parts[] = get_rate_limit_bar(
            '7d',
            (int)$input_data['rate_limits']['seven_day']['used_percentage'],
            $resets_at,
            7 * 86400
        );
    }

    $line2 = implode('  ', $line2_parts);
    $line2_slot = implode('', array_map(fn($text) => '  ' . $text, $slot_texts['line2']));

    if (!empty($input_data['session_id'])) {
        $session = getMsg($input_data['session_id'], 'dark_gray');
        // Claude Code passes the terminal width as COLUMNS; a wrapped line would split the id mid-copy.
        $cols = (int)getenv('COLUMNS');
        $fits = $cols <= 0 || visible_width($line2 . $line2_slot) + 3 + strlen($input_data['session_id']) <= $cols;
        $line2 .= $fits ? ' | ' . $session . $line2_slot : $line2_slot . "\n" . $session;
    } else {
        $line2 .= $line2_slot;
    }

    return implode("\n", array_merge([$line1, $line2], $slot_texts['below']));
}

/**
 * Format text with optional color.
 *
 * @param string $text The text to format
 * @param string $color Color name from the color() function palette
 * @return string Formatted text with ANSI color codes
 */
function getMsg($text, $color = '') {
    if ($color) {
        $text = color($color) . $text . color('none');
    }

    return $text;
}

/**
 * Get a cli-formatted color indicator.
 *
 * @since  1.0.0
 *
 * @param  string $color Color to get.
 *
 * @return string
 */
function color($color) {
    $colors = [
        'red_bg'        => "\e[1;37;41m",
        'none'          => "\033[0m",
        'default'       => "\033[39m",
        'black'         => "\033[30m",
        'red'           => "\033[31m",
        'green'         => "\033[32m",
        'yellow'        => "\033[33m",
        'blue'          => "\033[34m",
        'magenta'       => "\033[35m",
        'cyan'          => "\033[36m",
        'light_gray'    => "\033[37m",
        'dark_gray'     => "\033[90m",
        'light_red'     => "\033[91m",
        'light_green'   => "\033[92m",
        'light_yellow'  => "\033[93m",
        'light_blue'    => "\033[94m",
        'light_magenta' => "\033[95m",
        'light_cyan'    => "\033[96m",
        'white'         => "\033[97m",
    ];

    return $color && isset($colors[$color])
        ? $colors[$color]
        : '';
}

/**
 * Main function that reads JSON from stdin and outputs formatted status line.
 */
function main() {
    try {
        // Read JSON input from stdin
        $input = stream_get_contents(STDIN);
        $input_data = json_decode($input, true);

        if ($input_data === null) {
            echo getMsg("💭 JSON decode error", 'red') . "\n";
            exit(0);
        }

        // Slot scripts run while the rest of the line is built
        $slots = start_slots($input);

        // Generate status line
        $status_line = generate_status_line($input_data, $slots);

        // Log the status line event
        log_status_line($input_data, $status_line);

        // Output the status line
        echo $status_line . "\n";

        exit(0);

    } catch (Exception $e) {
        // Handle any errors gracefully
        echo getMsg("💭 Error: " . $e->getMessage(), 'red') . "\n";
        exit(0);
    }
}

main();
?>