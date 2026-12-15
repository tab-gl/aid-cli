//! `aid logout` — delete the stored session.

use crate::auth::token;
use crate::error::{AidError, Result};
use crate::terminal::success;

const USAGE: &str = "Usage: aid logout";

pub fn run(args: &[String]) -> Result<()> {
    if args.len() == 1 && matches!(args[0].as_str(), "--help" | "-h") {
        println!("{USAGE}");
        return Ok(());
    }
    if !args.is_empty() {
        return Err(AidError::new(USAGE));
    }
    token::clear()?;
    success("Signed out. Local tokens deleted.");
    Ok(())
}
