# mcp-email-server — IMAP/SMTP MCP server (Wh1isper/mcp-email-server): Proton
# through hydroxide and Gmail over IMAP, served to Aperture by
# hosts/rpi5/agents/mcp-bridges.nix.
{ python3Packages, fetchFromGitHub }:
let
  # Upstream pins mcp<2: 1.16.0 imports mcp.server.fastmcp, which mcp 2.x
  # removed (renamed MCPServer), and it drives mcp's stdio internals directly.
  # With nixpkgs' mcp 2.3.0 every initialize crashed (2026-12-04).
  mcp = python3Packages.mcp.overridePythonAttrs (_old: {
    version = "1.30.0";
    src = fetchFromGitHub {
      owner = "modelcontextprotocol";
      repo = "python-sdk";
      tag = "v1.30.0";
      hash = "sha256-EkmTqsK+vBJcURuwFkhtNJMFgtzgw/7Cd+Fpav4P/ko=";
    };
    dependencies =
      with python3Packages;
      [
        anyio
        httpx
        httpx-sse
        jsonschema
        pydantic
        pydantic-settings
        pyjwt
        python-multipart
        sse-starlette
        starlette
        typing-extensions
        typing-inspection
        uvicorn
      ]
      ++ pyjwt.optional-dependencies.crypto;
    # The 2.x suite's disabled-test list does not apply to 1.x.
    doCheck = false;
  });
  # nixpkgs' aioimaplib 2.0.1 fails 2 of its own tests (test_store*, an imaplib2
  # tuple-shape mismatch in the test server), not in the client code we call.
  aioimaplib = python3Packages.aioimaplib.overridePythonAttrs { doCheck = false; };
in
python3Packages.buildPythonApplication rec {
  pname = "mcp-email-server";
  # renovate: datasource=pypi depName=mcp-email-server
  version = "1.16.0";
  pyproject = true;

  src = python3Packages.fetchPypi {
    pname = "mcp_email_server";
    inherit version;
    hash = "sha256-vTW6TZj+eP9qL45zwmOg5L5FMFcWJ4bpYDlZiDr+JOs=";
  };

  # nixpkgs trails upstream's floors (filelock 3.20 vs >=3.32); no API it uses changed.
  pythonRelaxDeps = true;

  build-system = [ python3Packages.hatchling ];

  dependencies = [
    aioimaplib
    mcp
  ]
  ++ (with python3Packages; [
    aiosmtplib
    anyio
    beautifulsoup4
    click
    filelock
    jinja2
    keyring
    loguru
    pydantic
    pydantic-settings
    starlette
    tomli-w
    typer
    uvicorn
  ]);

  # The package root imports nothing; app is where the mcp import broke.
  pythonImportsCheck = [
    "mcp_email_server"
    "mcp_email_server.app"
  ];

  meta = {
    description = "MCP server to read, search, organise and send email over IMAP/SMTP";
    homepage = "https://github.com/Wh1isper/mcp-email-server";
    mainProgram = "mcp-email-server";
  };
}
