// Exercise Studio's project and loader builders in Node without booting the DOM.
// SPDX-License-Identifier: Apache-2.0
"use strict";

const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

module.exports = function loadApp(bundle) {
  const root = path.resolve(__dirname, "../../web/studio");
  const { WirelingoCore } = require(bundle ? path.resolve(bundle) : path.join(root, "wirelingo_core.js"));
  const source = fs.readFileSync(path.join(root, "app.js"), "utf8");
  const app = { window: { WirelingoCore } };
  const hook = 'if (document.readyState === "loading")';
  if (!source.includes(hook)) throw new Error("Studio boot site changed");
  vm.runInNewContext(source.replace(hook, `
    Object.assign(globalThis, { state, buildWldSimProject, buildProjectSimSpec, generateMicroPythonSnippet });
    return;
    ${hook}
  `), app);
  app.state.ideMode = "wld";
  return {
    studio: WirelingoCore.studio,
    project(compiled, txFifo = []) {
      app.state.wldCoreIdx = compiled.core;
      app.state.project = app.buildWldSimProject(compiled, txFifo, 24);
      return app.buildProjectSimSpec(app.state.project);
    },
    loader: app.generateMicroPythonSnippet,
  };
};
