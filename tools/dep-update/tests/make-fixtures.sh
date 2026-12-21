#!/usr/bin/env bash
# Builds a polyglot monorepo with deliberately old dependency versions and real lock files.
set -euo pipefail
R="${1:?target dir}"
rm -rf "$R"; mkdir -p "$R"; cd "$R"
git init -q; git config user.email t@example.com; git config user.name test

# ---- React app, npm (lock generated from exact pins, then relaxed to ranges)
mkdir -p apps/web-react && cd apps/web-react
cat > package.json <<'J'
{
  "name": "web-react",
  "version": "1.0.0",
  "private": true,
  "scripts": { "test": "node -e \"require('lodash'); console.log('ok')\"" },
  "dependencies": {
    "react": "17.0.1",
    "react-dom": "17.0.1",
    "axios": "0.21.1",
    "lodash": "4.17.15",
    "my-lib": "file:../../packages/ui"
  },
  "devDependencies": {
    "@testing-library/react": "12.0.0",
    "prettier": "2.2.1"
  }
}
J
npm install --package-lock-only --ignore-scripts --no-audit --no-fund >/dev/null 2>&1
python3 - <<'P'
import re
s = open("package.json").read()
for n, v in [("react", "^17.0.1"), ("react-dom", "^17.0.1"), ("axios", "^0.21.1"), ("@testing-library/react", "^12.0.0"), ("prettier", "~2.2.1")]:
    s = re.sub(r'("%s": ")[^"]+(")' % re.escape(n), lambda m: m.group(1) + v + m.group(2), s)
open("package.json", "w").write(s)
P
npm install --package-lock-only --ignore-scripts --no-audit --no-fund >/dev/null 2>&1
cd "$R"

# ---- Angular app, pnpm
mkdir -p apps/admin-angular && cd apps/admin-angular
cat > package.json <<'J'
{
  "name": "admin-angular",
  "version": "0.0.0",
  "private": true,
  "dependencies": {
    "@angular/common": "15.0.0",
    "@angular/core": "15.0.0",
    "rxjs": "7.5.0",
    "tslib": "2.4.0",
    "zone.js": "0.12.0"
  },
  "devDependencies": {
    "typescript": "4.8.2"
  }
}
J
echo '{}' > angular.json
pnpm install --lockfile-only --ignore-scripts >/dev/null 2>&1
python3 - <<'P'
import re
s = open("package.json").read()
for n, v in [("@angular/common", "^15.0.0"), ("@angular/core", "^15.0.0"), ("rxjs", "~7.5.0"), ("tslib", "^2.4.0"), ("zone.js", "~0.12.0"), ("typescript", "~4.8.2")]:
    s = re.sub(r'("%s": ")[^"]+(")' % re.escape(n), lambda m: m.group(1) + v + m.group(2), s)
open("package.json", "w").write(s)
P
pnpm install --lockfile-only --ignore-scripts >/dev/null 2>&1
cd "$R"

# ---- Yarn v1 workspaces (one app, two members)
mkdir -p packages/ui packages/utils
cat > package.json <<'J'
{
  "name": "monorepo-root",
  "private": true,
  "workspaces": ["packages/*"],
  "devDependencies": { "eslint": "^7.20.0" }
}
J
cat > packages/ui/package.json <<'J'
{ "name": "@acme/ui", "version": "1.0.0", "dependencies": { "classnames": "^2.2.6", "@acme/utils": "1.0.0" } }
J
cat > packages/utils/package.json <<'J'
{ "name": "@acme/utils", "version": "1.0.0", "dependencies": { "dayjs": "^1.10.0", "uuid": "^8.0.0" } }
J
# pin exact versions for the lock, then relax
python3 - <<'P'
import json
for f, pins in [("package.json", {"eslint": "7.20.0"}), ("packages/ui/package.json", {"classnames": "2.2.6"}), ("packages/utils/package.json", {"dayjs": "1.10.0", "uuid": "8.0.0"})]:
    d = json.load(open(f))
    for sec in ("dependencies", "devDependencies"):
        for k in list((d.get(sec) or {})):
            if k in pins: d[sec][k] = pins[k]
    json.dump(d, open(f, "w"), indent=2); open(f, "a").write("\n")
P
yarn install --ignore-scripts --non-interactive --silent >/dev/null 2>&1
python3 - <<'P'
import json, re
ranges = {"eslint": "^7.20.0", "classnames": "^2.2.6", "dayjs": "^1.10.0", "uuid": "^8.0.0"}
for f in ("package.json", "packages/ui/package.json", "packages/utils/package.json"):
    d = json.load(open(f))
    for sec in ("dependencies", "devDependencies"):
        for k in list((d.get(sec) or {})):
            if k in ranges: d[sec][k] = ranges[k]
    json.dump(d, open(f, "w"), indent=2); open(f, "a").write("\n")
lock = open("yarn.lock").read()
for k, r in ranges.items():  # same resolved versions, now recorded under the caret range
    lock = re.sub(r'^(")?%s@%s(")?:' % (re.escape(k), re.escape(r[1:])), '%s@%s:' % (k, r), lock, flags=re.M)
open("yarn.lock", "w").write(lock)
P
yarn install --ignore-scripts --non-interactive --frozen-lockfile --silent >/dev/null 2>&1 || { echo "yarn lock not consistent"; exit 1; }
rm -rf node_modules packages/*/node_modules

# ---- Node service without lock file
mkdir -p services/api-node
cat > services/api-node/package.json <<'J'
{
  "name": "api-node",
  "version": "1.0.0",
  "dependencies": { "express": "^4.17.1", "dotenv": "^8.2.0" }
}
J

# ---- Python pip (two requirement files + a hash-pinned one)
mkdir -p services/py-req
cat > services/py-req/requirements.txt <<'T'
# runtime
requests==2.25.0
flask==2.0.0  # web framework
werkzeug==2.0.0
urllib3>=1.26
python-dateutil~=2.8.0
-r requirements-common.txt
T
cat > services/py-req/requirements-common.txt <<'T'
six==1.15.0
T
cat > services/py-req/requirements-dev.txt <<'T'
pytest==7.0.0
T

# ---- Poetry project
mkdir -p services/py-poetry && cd services/py-poetry
cat > pyproject.toml <<'T'
[tool.poetry]
name = "py-poetry"
version = "0.1.0"
description = ""
authors = ["Test <t@example.com>"]
package-mode = false

[tool.poetry.dependencies]
python = "^3.10"
httpx = "0.23.0"
pydantic = { version = "1.9.0", extras = ["email"] }

[tool.poetry.group.dev.dependencies]
pytest = "7.1.0"

[build-system]
requires = ["poetry-core"]
build-backend = "poetry.core.masonry.api"
T
poetry lock >/dev/null 2>&1
sed -i -e 's/^httpx = "0.23.0"/httpx = "^0.23.0"/' -e 's/version = "1.9.0"/version = "^1.9.0"/' -e 's/^pytest = "7.1.0"/pytest = "^7.1.0"/' pyproject.toml
poetry lock >/dev/null 2>&1
cd "$R"

# ---- uv project (PEP 621 + dependency groups)
mkdir -p services/py-uv && cd services/py-uv
cat > pyproject.toml <<'T'
[project]
name = "py-uv"
version = "0.1.0"
requires-python = ">=3.10"
dependencies = [
    "fastapi==0.95.0",
    "uvicorn==0.20.0",
]

[dependency-groups]
dev = ["ruff==0.1.0"]

[tool.uv]
package = false
T
uv lock -q >/dev/null 2>&1
sed -i -e 's/"fastapi==0.95.0"/"fastapi>=0.95.0"/' -e 's/"uvicorn==0.20.0"/"uvicorn[standard]>=0.20.0,<1"/' -e 's/"ruff==0.1.0"/"ruff>=0.1.0"/' pyproject.toml
uv lock -q >/dev/null 2>&1
cd "$R"

# ---- Maven multi-module (versions via properties and direct)
mkdir -p services/java-maven/core services/java-maven/web
cat > services/java-maven/pom.xml <<'X'
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <groupId>com.acme</groupId>
  <artifactId>parent</artifactId>
  <version>1.0.0</version>
  <packaging>pom</packaging>
  <modules>
    <module>core</module>
    <module>web</module>
  </modules>
  <properties>
    <jackson.version>2.12.0</jackson.version>
  </properties>
</project>
X
cat > services/java-maven/core/pom.xml <<'X'
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <parent><groupId>com.acme</groupId><artifactId>parent</artifactId><version>1.0.0</version></parent>
  <artifactId>core</artifactId>
  <dependencies>
    <dependency>
      <groupId>com.fasterxml.jackson.core</groupId>
      <artifactId>jackson-databind</artifactId>
      <version>${jackson.version}</version>
    </dependency>
    <dependency>
      <groupId>com.google.guava</groupId>
      <artifactId>guava</artifactId>
      <version>30.0-jre</version>
    </dependency>
  </dependencies>
</project>
X
cat > services/java-maven/web/pom.xml <<'X'
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <parent><groupId>com.acme</groupId><artifactId>parent</artifactId><version>1.0.0</version></parent>
  <artifactId>web</artifactId>
  <dependencies>
    <dependency>
      <groupId>org.apache.commons</groupId>
      <artifactId>commons-lang3</artifactId>
      <version>3.11</version>
    </dependency>
  </dependencies>
</project>
X

# ---- .NET single project + Central Package Management solution
mkdir -p services/dotnet-api services/dotnet-cpm/src/A services/dotnet-cpm/src/B
cat > services/dotnet-api/Api.csproj <<'X'
<Project Sdk="Microsoft.NET.Sdk.Web">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Newtonsoft.Json" Version="12.0.1" />
    <PackageReference Include="Serilog">
      <Version>2.10.0</Version>
    </PackageReference>
    <PackageReference Include="Polly" Version="7.2.1" />
  </ItemGroup>
</Project>
X
cat > services/dotnet-cpm/Directory.Packages.props <<'X'
<Project>
  <PropertyGroup>
    <ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally>
  </PropertyGroup>
  <ItemGroup>
    <PackageVersion Include="Dapper" Version="2.0.78" />
    <PackageVersion Include="Newtonsoft.Json" Version="13.0.1" />
  </ItemGroup>
</Project>
X
for p in A B; do cat > services/dotnet-cpm/src/$p/$p.csproj <<X
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup><TargetFramework>net8.0</TargetFramework></PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Dapper" />
    <PackageReference Include="Newtonsoft.Json" />
  </ItemGroup>
</Project>
X
done

# ---- unsupported + ignored folders
mkdir -p tools/gradle-app && echo 'plugins { id "java" }' > tools/gradle-app/build.gradle
mkdir -p apps/web-react/node_modules/fake && echo '{"name":"fake","dependencies":{"x":"1.0.0"}}' > apps/web-react/node_modules/fake/package.json
printf 'node_modules/\n.venv/\n' > .gitignore
git add -A && git commit -qm "fixture"
echo "fixture ready: $R"
