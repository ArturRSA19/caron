// Compiled from withfig/autocomplete (MIT License, Copyright (c) 2021 Hercules Labs Inc.)
// Runtime target: Apple JavaScriptCore (local-only, no network access).
(function () {
"use strict";
const { filepaths } = globalThis.__caronGenerators;
const completionSpec = {
    name: "cd",
    description: "Change the shell working directory",
    args: {
        generators: filepaths({
            showFolders: "only"
        }),
        filterStrategy: "fuzzy",
        suggestions: [
            {
                name: "-",
                description: "Switch to the last used folder",
                hidden: true
            },
            {
                name: "~",
                description: "Switch to the home directory",
                hidden: true
            }
        ]
    }
};
return (completionSpec);


//# sourceURL=cd.ts
})();
