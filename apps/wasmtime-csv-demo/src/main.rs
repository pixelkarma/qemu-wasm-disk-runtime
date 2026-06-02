use html_escape::encode_text;
use std::error::Error;
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, Write};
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

    let csv_path = "/srv/state/requests.csv";
    let is_warmup = fs::remove_file("/srv/state/.warmup").is_ok();

    if !is_warmup {
        let mut csv_file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(csv_path)?;
        writeln!(csv_file, "request,{now_ms}")?;
        csv_file.flush()?;
        drop(csv_file);
    }

    if File::open(csv_path).is_err() {
        File::create(csv_path)?;
    }

    let csv_file = OpenOptions::new().read(true).open(csv_path)?;
    let reader = BufReader::new(csv_file);

    let mut request_rows = Vec::new();
    for (index, line) in reader.lines().enumerate() {
        let line = line?;
        let mut parts = line.splitn(2, ',');
        let _kind = parts.next();
        let requested_at_ms = parts.next().unwrap_or("").trim();
        if requested_at_ms.is_empty() {
            continue;
        }
        request_rows.push((index + 1, requested_at_ms.to_string()));
    }

    let mut table_rows = String::new();
    for (id, requested_at_ms) in request_rows.iter().rev() {
        table_rows.push_str(&format!(
            "<tr><td>{}</td><td>{}</td></tr>",
            id,
            encode_text(requested_at_ms)
        ));
    }

    let body = format!(
        r#"<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Wasmtime CSV Demo</title>
  <style>
    body {{ font-family: sans-serif; max-width: 760px; margin: 48px auto; line-height: 1.45; }}
    table {{ border-collapse: collapse; width: 100%; }}
    th, td {{ border-bottom: 1px solid #ddd; padding: 8px 10px; text-align: left; }}
    code {{ background: #f3f3f3; padding: 2px 4px; }}
  </style>
</head>
<body>
  <h1>Wasmtime CSV Demo</h1>
  <p>This request was recorded in <code>/srv/state/requests.csv</code>.</p>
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
