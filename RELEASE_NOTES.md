Unreleased native command fixes

- Allow other sessions to make progress while native commands wait for descriptor
  input, read lines, sleep through the native APIs, or follow files with tail.
  Preserve the original file path when tail follows rotation.
- Acknowledge cancellation early only while a worker is parked reacquiring cwd,
  retaining its cleanup and blocking new commands in that session until cleanup
  finishes. Active commands complete after cleanup. Observe cancellation in
  AWK and sed computation loops.
- Yield every recursive cwd reservation during compound commands, substitutions,
  and pclose waits, so nested waiting commands allow other sessions to progress.
- Run popen children concurrently over real pipes, wait for them on pclose, and
  clean up their lifetime when the creating command exits.
- Release sed programs, compiled regular expressions, grep patterns, and output
  descriptors on normal completion and errors.
- Apply redirections in source order, preserve arguments after redirections, and
  handle append combined with stderr merging correctly. Support `>& file` and
  discard redirections, and route errors through earlier stderr redirections.
- Preserve stream error indicators on allocation failures so sed in-place
  editing discards partial output instead of replacing the original file.
- Preserve terminal identity across async stream copies and keep `xargs -o`
  connected to the session's terminal input through pipelines.
- Read unbuffered descriptor input in bounded blocks, preserving cancellation,
  EOF, error flags, and file positions without per-byte system calls.
- Apply stderr merging to the selected pipeline stage and clear readiness flags
  when select, pselect, and poll time out.

Native computation and unwrapped blocking calls still share working-directory
ownership across sessions. Release builds should ship the rebuilt core and
command frameworks together.
rootshell's output readers must also stop after draining queued bytes when a
timeout or parked cancellation returns before the native worker's cleanup.
Its Swift interpreter must preserve quoted redirect targets and descriptor
closing targets when reconstructing native command strings, and apply inherited
stderr before a nested command's explicit redirects. Earlier stdout descriptor
copies must keep their inherited sink after later stdout redirects.
Foreground stdout capture must retain terminal stdin forwarding; pipeline child
interpreters must retain their provided input streams.
Script keyboard Ctrl-D must signal stdin EOF for ordinary commands while
preserving literal Ctrl-D for interactive programs.
Large script pastes must use a serialized background writer with ordered EOF
and cancellation scoped to each command, keeping the main actor responsive.
Interactive Ctrl-C must replace queued paste and retry through pipe backpressure.
Non-interactive interruption must cancel that writer and close both write
descriptors so native reads receive EOF even without cancellation-aware wrappers.
