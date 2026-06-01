use html_escape::encode_text;
use rusqlite::{params, Connection};
use std::error::Error;
use std::fs;
use std::time::{SystemTime, UNIX_EPOCH};

fn main() {
    match render_response() {
        Ok(response) => print!("{response}"),
        Err(err) => {
            print!(
                "HTTP/1.1 500 Internal Server Error\r\ncontent-type: text/plain\r\nconnection: close\r\n\r\n{}\n",
                err
            );
        }
    }
}

fn render_response() -> Result<String, Box<dyn Error>> {
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)?
        .as_millis()
        .to_string();

    let db = Connection::open("/srv/state/requests.db")?;
    db.execute(
        "CREATE TABLE IF NOT EXISTS requests (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            requested_at_ms TEXT NOT NULL
        )",
        [],
    )?;

    let is_warmup = fs::remove_file("/srv/state/.warmup").is_ok();
    if !is_warmup {
        db.execute(
            "INSERT INTO requests (requested_at_ms) VALUES (?)",
            params![now_ms],
        )?;
    }

    let mut stmt =
        db.prepare("SELECT id, requested_at_ms FROM requests ORDER BY id DESC")?;
    let rows = stmt.query_map([], |row| {
        Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
    })?;

    let mut table_rows = String::new();
    for row in rows {
        let (id, requested_at_ms) = row?;
        table_rows.push_str(&format!(
            "<tr><td>{}</td><td>{}</td></tr>",
            id,
            encode_text(&requested_at_ms)
        ));
    }

    let body = format!(
        r#"<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Wasmtime SQLite Demo</title>
  <style>
    body {{ font-family: sans-serif; max-width: 760px; margin: 48px auto; line-height: 1.45; }}
    table {{ border-collapse: collapse; width: 100%; }}
    th, td {{ border-bottom: 1px solid #ddd; padding: 8px 10px; text-align: left; }}
    code {{ background: #f3f3f3; padding: 2px 4px; }}
  </style>
</head>
<body>
  <h1>Wasmtime SQLite Demo</h1>
  <p>This request was recorded in <code>/srv/state/requests.db</code>.</p>
  <table>
    <thead><tr><th>ID</th><th>Timestamp ms since Unix epoch</th></tr></thead>
    <tbody>{}</tbody>
  </table>
</body>
</html>"#,
        table_rows
    );

    Ok(format!(
        "HTTP/1.1 200 OK\r\ncontent-type: text/html; charset=utf-8\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{}",
        body.len(),
        body
    ))
}
