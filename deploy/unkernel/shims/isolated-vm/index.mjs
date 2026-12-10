import vm from "node:vm";

function copyValue(value) {
    if (value === null || value === undefined) return value;
    const t = typeof value;
    if (t === "string" || t === "number" || t === "boolean" || t === "bigint") {
        return value;
    }
    try {
        return structuredClone(value);
    } catch {
        return value;
    }
}

export class Reference {
    #value;

    constructor(value) {
        this.#value = value;
    }

    async copy() {
        return copyValue(this.#value);
    }

    copySync() {
        return copyValue(this.#value);
    }

    deref() {
        return this.#value;
    }

    async set(key, value) {
        if (this.#value && (typeof this.#value === "object" || typeof this.#value === "function")) {
            this.#value[key] = value;
        }
    }

    setSync(key, value) {
        if (this.#value && (typeof this.#value === "object" || typeof this.#value === "function")) {
            this.#value[key] = value;
        }
    }

    async get(key) {
        return this.#value?.[key];
    }

    getSync(key) {
        return this.#value?.[key];
    }

    release() {
        this.#value = undefined;
    }
}

export class Context {
    #ctx;
    #released = false;
    global;

    constructor() {
        const sandbox = Object.create(null);
        this.#ctx = vm.createContext(sandbox);
        this.global = new Reference(this.#ctx);
    }

    get _vmContext() {
        if (this.#released) {
            throw new Error("Context has been released");
        }
        return this.#ctx;
    }

    async eval(code, options = {}) {
        return this.evalSync(code, options);
    }

    evalSync(code, options = {}) {
        const script = new Script(code);
        return script.runSync(this, options);
    }

    release() {
        this.#released = true;
        this.global.release();
        this.#ctx = null;
    }
}

export class Script {
    #script;
    #released = false;

    constructor(code, options = {}) {
        const scriptOpts = {};
        if (options?.filename) scriptOpts.filename = options.filename;
        this.#script = new vm.Script(String(code), scriptOpts);
    }

    async run(context, options = {}) {
        return this.runSync(context, options);
    }

    runSync(context, options = {}) {
        if (this.#released) {
            throw new Error("Script has been released");
        }
        const vmCtx = context instanceof Context ? context._vmContext : context;
        const runOpts = {};
        if (typeof options?.timeout === "number" && Number.isFinite(options.timeout)) {
            runOpts.timeout = options.timeout;
        }
        const result = this.#script.runInContext(vmCtx, runOpts);
        return options?.copy ? copyValue(result) : result;
    }

    release() {
        this.#released = true;
        this.#script = null;
    }
}

export class Isolate {
    #disposed = false;
    #contexts = new Set();
    #scripts = new Set();

    constructor(_options = {}) {}

    get isDisposed() {
        return this.#disposed;
    }

    #assertAlive() {
        if (this.#disposed) {
            throw new Error("Isolate is disposed");
        }
    }

    async createContext() {
        return this.createContextSync();
    }

    createContextSync() {
        this.#assertAlive();
        const ctx = new Context();
        this.#contexts.add(ctx);
        return ctx;
    }

    async compileScript(code, options = {}) {
        return this.compileScriptSync(code, options);
    }

    compileScriptSync(code, options = {}) {
        this.#assertAlive();
        const script = new Script(code, options);
        this.#scripts.add(script);
        return script;
    }

    dispose() {
        if (this.#disposed) return;
        this.#disposed = true;
        for (const ctx of this.#contexts) ctx.release();
        for (const script of this.#scripts) script.release();
        this.#contexts.clear();
        this.#scripts.clear();
    }
}

const ivm = {
    Isolate,
    Context,
    Script,
    Reference,
};

export default ivm;
