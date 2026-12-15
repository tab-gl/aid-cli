//! Terminal layer: output formatting, accessibility flags, progress, and prompts.

pub mod output;
pub mod prompts;
pub mod spinner;

pub use output::{
    bold, clear_screen, command_list, configure_ui, detail, dim, failure, failure_detailed, faint,
    fields, format_bytes, glyph, green, heading, info, info_line, is_json_mode, is_no_interactive,
    is_quiet, is_screen_reader, is_verbose, json_output, red, show_banner, step_banner, success,
    table, text, usage, use_ascii, warn, UiOptions,
};
pub use prompts::{confirm, is_interactive, prompt, prompt_step, select, SelectOption, StepInput};
pub use spinner::ProgressBar;
