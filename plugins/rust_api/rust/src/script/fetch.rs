use rquickjs::function::{Async, Opt};
use rquickjs::{Ctx, Function, Object, Result, Value};
use std::time::Duration;

const REQUEST_TIMEOUT: Duration = Duration::from_secs(10);

fn js_error(message: impl Into<String>) -> rquickjs::Error {
    rquickjs::Error::new_from_js_message("string", "fetch", message.into())
}

fn build_client(proxy: Option<&str>, timeout: Duration) -> Result<reqwest::Client> {
    let _ = rustls::crypto::ring::default_provider().install_default();

    let mut builder = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(5))
        .timeout(timeout)
        .danger_accept_invalid_certs(true);

    if let Some(proxy) = proxy {
        let proxy = reqwest::Proxy::all(proxy)
            .map_err(|error| js_error(error.to_string()))?
            .no_proxy(reqwest::NoProxy::from_string("127.0.0.0/8,::1,localhost"));
        builder = builder.proxy(proxy);
    }

    builder.build().map_err(|error| js_error(error.to_string()))
}

pub fn install<'js>(ctx: &Ctx<'js>, proxy: Option<&str>) -> Result<()> {
    install_with_timeout(ctx, proxy, REQUEST_TIMEOUT)
}

fn install_with_timeout<'js>(ctx: &Ctx<'js>, proxy: Option<&str>, timeout: Duration) -> Result<()> {
    let client = build_client(proxy, timeout)?;
    let fetch = Function::new(
        ctx.clone(),
        Async(
            move |ctx: Ctx<'js>, url: String, options: Opt<Object<'js>>| {
                let client = client.clone();
                get(ctx, client, url, options)
            },
        ),
    )?;
    ctx.globals().set("fetch", fetch)
}

async fn get<'js>(
    ctx: Ctx<'js>,
    client: reqwest::Client,
    url: String,
    options: Opt<Object<'js>>,
) -> Result<Object<'js>> {
    let mut method = None;
    let mut body = None;
    let mut referer = None;
    let mut headers = Vec::new();

    if let Some(options) = &options.0 {
        method = options.get::<_, String>("method").ok();
        body = options.get::<_, String>("body").ok();
        referer = options.get::<_, String>("referer").ok();
        if let Ok(values) = options.get::<_, Object>("headers") {
            for entry in values.props::<String, String>() {
                headers.push(entry?);
            }
        }
    }
    drop(options);

    let method = method.unwrap_or_else(|| "GET".to_owned());
    let mut request = if method.eq_ignore_ascii_case("GET") {
        client.get(&url)
    } else if method.eq_ignore_ascii_case("POST") {
        client.post(&url)
    } else {
        return Err(rquickjs::Exception::throw_message(
            &ctx,
            &format!("unsupported method: {method}"),
        ));
    };
    if let Some(body) = body {
        request = request.body(body);
    }
    if let Some(referer) = referer {
        request = request.header("Referer", referer.as_str());
    }
    for (key, value) in headers {
        request = request.header(key.as_str(), value.as_str());
    }

    let response = request
        .send()
        .await
        .map_err(|error| rquickjs::Exception::throw_message(&ctx, &error.to_string()))?;
    let status = response.status().as_u16();
    let text = response
        .text()
        .await
        .map_err(|error| rquickjs::Exception::throw_message(&ctx, &error.to_string()))?;

    let result = Object::new(ctx.clone())?;
    result.set("status", status)?;
    result.set("text", text.clone())?;

    let parse_json = Function::new(ctx.clone(), move |ctx: Ctx<'js>| -> Result<Value<'js>> {
        ctx.json_parse(text.clone())
    })?;
    result.set("json", parse_json)?;

    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rquickjs::{AsyncContext, AsyncRuntime, CatchResultExt};
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;
    use std::thread;

    type TestResult<T> = std::result::Result<T, String>;

    fn serve_once(response: &'static str) -> (String, thread::JoinHandle<Vec<String>>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let url = format!("http://127.0.0.1:{port}/");

        let handle = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut headers = Vec::new();
            loop {
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                let line = line.trim_end().to_owned();
                if line.is_empty() {
                    break;
                }
                headers.push(line);
            }
            let mut stream = stream;
            stream.write_all(response.as_bytes()).unwrap();
            headers
        });

        (url, handle)
    }

    fn serve_after(response: &'static str, delay: Duration) -> (String, thread::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let url = format!("http://127.0.0.1:{port}/");

        let handle = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            thread::sleep(delay);
            let mut stream = stream;
            let _ = stream.write_all(response.as_bytes());
        });

        (url, handle)
    }

    fn serve_post(
        response: &'static str,
    ) -> (String, thread::JoinHandle<(String, Vec<String>, String)>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let url = format!("http://127.0.0.1:{port}/");

        let handle = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut request_line = String::new();
            reader.read_line(&mut request_line).unwrap();
            let mut headers = Vec::new();
            loop {
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                let line = line.trim_end().to_owned();
                if line.is_empty() {
                    break;
                }
                headers.push(line);
            }
            let content_length = headers
                .iter()
                .find_map(|header| {
                    header
                        .to_ascii_lowercase()
                        .strip_prefix("content-length:")
                        .and_then(|value| value.trim().parse().ok())
                })
                .unwrap_or(0);
            let mut body = vec![0; content_length];
            reader.read_exact(&mut body).unwrap();
            let mut stream = stream;
            stream.write_all(response.as_bytes()).unwrap();

            (
                request_line.trim_end().to_owned(),
                headers,
                String::from_utf8(body).unwrap(),
            )
        });

        (url, handle)
    }

    fn eval_with_timeout(script: &str, timeout: Duration) -> TestResult<String> {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|error| error.to_string())?;
        runtime.block_on(async {
            let runtime = AsyncRuntime::new().map_err(|error| error.to_string())?;
            let context = AsyncContext::full(&runtime)
                .await
                .map_err(|error| error.to_string())?;
            context
                .async_with(async |ctx| {
                    install_with_timeout(&ctx, None, timeout)
                        .catch(&ctx)
                        .map_err(super::super::describe)?;
                    let value: Value = ctx
                        .eval(script.as_bytes())
                        .catch(&ctx)
                        .map_err(super::super::describe)?;
                    let value = match value.as_promise() {
                        Some(promise) => promise
                            .clone()
                            .into_future::<Value>()
                            .await
                            .catch(&ctx)
                            .map_err(super::super::describe)?,
                        None => value,
                    };
                    let json = ctx
                        .json_stringify(value)
                        .catch(&ctx)
                        .map_err(super::super::describe)?
                        .ok_or_else(|| "result is not JSON".to_owned())?;
                    json.to_string().map_err(|error| error.to_string())
                })
                .await
        })
    }

    fn eval(script: &str) -> TestResult<String> {
        eval_with_timeout(script, REQUEST_TIMEOUT)
    }

    #[test]
    fn returns_status_and_text_for_a_successful_get() {
        let (url, handle) = serve_once("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello");

        let result = eval(&format!(
            "(async () => {{ const r = await fetch('{url}'); return {{ status: r.status, text: r.text }}; }})()"
        ))
        .unwrap();

        handle.join().unwrap();
        assert_eq!(result, r#"{"status":200,"text":"hello"}"#);
    }

    #[test]
    fn sends_custom_headers_and_referer() {
        let (url, handle) = serve_once("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");

        eval(&format!(
            "(async () => {{ await fetch('{url}', {{ headers: {{ 'X-Test': 'abc' }}, referer: 'https://example.com' }}); return null; }})()"
        ))
        .unwrap();

        let headers = handle.join().unwrap();
        assert!(headers
            .iter()
            .any(|header| header.eq_ignore_ascii_case("x-test: abc")));
        assert!(headers.iter().any(|header| header
            .to_ascii_lowercase()
            .starts_with("referer: https://example.com")));
    }

    #[test]
    fn posts_a_body() {
        let (url, handle) = serve_post("HTTP/1.1 201 Created\r\nContent-Length: 2\r\n\r\nok");

        let result = eval(&format!(
            "(async () => {{ const r = await fetch('{url}', {{ method: 'POST', body: 'a=1&b=2', headers: {{ 'Content-Type': 'application/x-www-form-urlencoded' }} }}); return {{ status: r.status, text: r.text }}; }})()"
        ))
        .unwrap();

        let (request_line, headers, body) = handle.join().unwrap();
        assert_eq!(request_line, "POST / HTTP/1.1");
        assert!(headers
            .iter()
            .any(|header| header.eq_ignore_ascii_case("content-length: 7")));
        assert_eq!(body, "a=1&b=2");
        assert_eq!(result, r#"{"status":201,"text":"ok"}"#);
    }

    #[test]
    fn parses_a_json_response_body() {
        let body = r#"{"ok":true,"value":42}"#;
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{}",
            body.len(),
            body
        );
        let (url, handle) = serve_once(Box::leak(response.into_boxed_str()));

        let result = eval(&format!(
            "(async () => {{ const r = await fetch('{url}'); return r.json(); }})()"
        ))
        .unwrap();

        handle.join().unwrap();
        assert_eq!(result, r#"{"ok":true,"value":42}"#);
    }

    #[test]
    fn a_connection_failure_is_a_catchable_error_not_a_panic() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        drop(listener);

        let error = eval(&format!(
            "(async () => {{ await fetch('http://127.0.0.1:{port}/'); }})()"
        ))
        .unwrap_err();

        assert!(!error.is_empty());
    }

    #[test]
    fn an_invalid_url_is_a_catchable_error() {
        let error = eval("(async () => { await fetch('not a url'); })()").unwrap_err();

        assert!(!error.is_empty());
    }

    #[test]
    fn a_slow_response_times_out() {
        let (url, handle) = serve_after(
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
            Duration::from_millis(300),
        );

        let error = eval_with_timeout(
            &format!("(async () => {{ await fetch('{url}'); }})()"),
            Duration::from_millis(50),
        )
        .unwrap_err();

        handle.join().unwrap();
        assert!(!error.is_empty());
    }
}
