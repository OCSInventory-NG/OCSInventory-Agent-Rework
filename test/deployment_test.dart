// OCSInventory Agent
// Copyright (C) OCSInventory
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program.  If not, see <http://www.gnu.org/licenses/>.

import 'dart:convert';
import 'dart:io';

import 'package:ocsinventory_agent/core/common/http_utils.dart';
import 'package:ocsinventory_agent/core/config.dart';
import 'package:ocsinventory_agent/core/deployment.dart';
import 'package:ocsinventory_agent/core/inventory/commands.dart';
import 'package:ocsinventory_agent/core/log.dart';
import 'package:test/test.dart';

class FakeConfig implements Config {
  final Map<String, dynamic> inventory;
  FakeConfig(this.inventory);

  @override
  dynamic getInventoryConfig(String key) => inventory[key];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.memberName == #getCoreConfig
          ? {
              "max_retry": 0,
              "auto_retry": false,
              "deployment_timeout": 10,
              "execution_timeout": 1,
            }[invocation.positionalArguments[1]]
          : null;
}

class FakeLogger implements Logger {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class FakeCommands implements Commands {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      Future<Map<String, Object>>.value(
          {"value": "", "status": true, "error": ""});
}

void main() {
  // Larger than the socket buffers, so the body is still streaming when
  // the response headers are returned.
  const fileSize = 5000000;
  late Directory tmp;
  late HttpServer server;
  late String url;
  late Deployment deployment;
  late List<Map<String, dynamic>> patches;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync("ocs_deployment_test");
    final cert = "${tmp.path}/cert.pem";
    final key = "${tmp.path}/key.pem";
    final openssl = Process.runSync("openssl", [
      ...["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1"],
      ...["-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost"],
      ...["-keyout", key, "-out", cert],
    ]);
    expect(openssl.exitCode, 0, reason: openssl.stderr.toString());

    patches = [];
    server = await HttpServer.bindSecure(
        "localhost",
        0,
        SecurityContext()
          ..useCertificateChain(cert)
          ..usePrivateKey(key));
    server.listen((request) async {
      if (request.method == "PATCH") {
        patches.add(jsonDecode(await utf8.decodeStream(request)));
      } else {
        request.response.add(List.filled(fileSize, 65));
      }
      await request.response.close();
    }, onError: (_) {}); // the first handshake is expected to fail

    url = "https://localhost:${server.port}";
    final config = FakeConfig({
      "url": url,
      "certificate": cert,
      "bypass-certificate": false,
      "data_directory": "${tmp.path}/data",
    });
    final logger = FakeLogger();
    deployment =
        Deployment(logger, config, HTTPUtils(logger, config), FakeCommands());
  });

  tearDown(() async {
    await server.close(force: true);
    tmp.deleteSync(recursive: true);
  });

  test("STORE downloads the file with the fallback certificate", () async {
    final result = await deployment.storeFile(
        1, "$url/media/file.bin", tmp.path, "STORE", "LIN");

    expect(result["status"], isTrue, reason: result["error"]);
    expect(File("${tmp.path}/file.bin").lengthSync(), fileSize);
  });

  test("a failed STORE is reported even if the next action succeeds", () async {
    Config.token = "token";
    deployment.results = [
      {"id": 3, "package": 1}
    ];
    deployment.actions = {
      1: [
        {
          "id": 1,
          "package": 1,
          "action_type": "STORE",
          "command": tmp.path,
          // Nothing listens on this port
          "file": {"file": "https://localhost:1/media/file.bin"},
        },
        {"id": 2, "package": 1, "action_type": "EXEC", "command": "true"},
      ]
    };

    await deployment.executeActions("LIN", 1);

    expect(patches.single["status"], 3);
    expect(patches.single["comment"], contains("Failed to download"));
  });
}
