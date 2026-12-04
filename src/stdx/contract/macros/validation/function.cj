/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.contract.macros.validation

import stdx.contract.macros.syntax.{Diagnostic, FunctionClause, FunctionContract, IdentifierSyntax, InheritClauseKind, TypeInheritTarget}
import std.ast.{DiagReportLevel, FuncDecl, Tokens, VarDecl, VarPattern, diagReport}
import std.collection.{ArrayList, HashSet, contains, isEmpty}

/**
 * @brief Validate a function-level contract against its `func` declaration.
 *
 * Checks that parameters, the callable name, and top-level local declarations avoid the
 * reserved `_contract_` and `_abs_` prefixes, that `ensures` return names do not collide
 * with the callable name, a parameter, or a contract `variable`, that clause names are
 * unique within their clause kind, and that contract `variable` names do not collide with
 * parameters.
 *
 * @param contract The parsed function contract to validate.
 * @param owner The function declaration carrying the contract.
 * @param hasBody Whether the declaration has a body to inspect for local declarations.
 * @return true when the contract is valid, false otherwise (diagnostics are reported).
 */
public func validateFunctionContract(contract: FunctionContract, owner: FuncDecl,
    hasBody!: Bool = true): Bool {
    let diagnostics = ArrayList<Diagnostic>()
    let parameters = ArrayList<String>()
    let variableNames = HashSet<String>()

    for (parameter in owner.funcParams) {
        parameters.add(parameter.identifier.value)
        validateReservedName(parameter.identifier.value, Tokens(parameter.identifier))
    }
    validateReservedName(owner.identifier.value, Tokens(owner.identifier))

    // Generated helper bindings (`_contract_r`, `_contract_pre_N`, `_contract_throws_N`, loop
    // indices, ...) are declared at the top level of the rewritten body, so user locals in that
    // same scope must not use the reserved prefix. Nested blocks live in narrower scopes and
    // cannot collide with the injected bindings.
    if (hasBody) {
        for (node in owner.block.nodes) {
            if (let variable: VarDecl <- node) {
                validateLocalDeclaration(variable)
            }
        }
    }

    for (clause in contract.clauses) {
        if (let Variable(variable) <- clause) {
            variableNames.add(variable.name.name)
        }
    }
    for (clause in contract.clauses) {
        if (let Ensures(c) <- clause && let Some(ret) <- c.ret) {
            if (ret.name == owner.identifier.value) {
                diagnostics.add(
                    Diagnostic("`ensures` return name `" + ret.name + "` collides with callable name",
                        "Contract", ret.tokens))
            } else if (parameters.contains(ret.name)) {
                diagnostics.add(
                    Diagnostic("`ensures` return name `" + ret.name + "` collides with parameter name",
                        "Contract", ret.tokens))
            } else if (variableNames.contains(ret.name)) {
                // `variable x` + `ensures x: ...` would rewrite the condition to the auxiliary
                // storage and bind the result to a dead `let x`, silently checking the wrong
                // value.
                diagnostics.add(
                    Diagnostic("`ensures` return name `" + ret.name + "` collides with contract variable name",
                        "Contract", ret.tokens))
            }
        }
    }
    collectContractNames(contract.clauses, diagnostics)
    validateVariableNames(contract.clauses, parameters, diagnostics)
    for (diagnostic in diagnostics) {
        diagnostic.show()
    }
    diagnostics.isEmpty()
}

/// Reject reserved prefixes on a top-level local declaration of the body.
func validateLocalDeclaration(variable: VarDecl): Unit {
    if (variable.identifier.value.size > 0) {
        validateReservedName(variable.identifier.value, Tokens(variable.identifier))
        return
    }
    if (let pattern: VarPattern <- variable.pattern) {
        validateReservedName(pattern.identifier.value, Tokens(pattern.identifier))
    }
}

/// A function-level `variable` is rewritten by name inside contract code, so a parameter
/// with the same name would silently capture the auxiliary storage instead. Report the
/// ambiguity instead of miscompiling. Local declarations no longer conflict: only the
/// contract gate blocks are rewritten, and they cannot bind business-code locals.
internal func validateVariableNames(clauses: ArrayList<FunctionClause>, parameters: ArrayList<String>,
    diagnostics: ArrayList<Diagnostic>): Unit {
    let names = HashSet<String>()
    for (clause in clauses) {
        if (let Variable(variable) <- clause) {
            names.add(variable.name.name)
        }
    }
    if (names.isEmpty()) {
        return
    }
    for (clause in clauses) {
        if (let Variable(variable) <- clause && parameters.contains(variable.name.name)) {
            diagnostics.add(
                Diagnostic("contract variable `${variable.name.name}` collides with the parameter of the same name",
                    "Contract", variable.name.tokens))
        }
    }
}

/**
 * @brief Report contract `variable` clauses colliding with members of the enclosing type.
 *
 * A function-level `variable` is rewritten by bare name inside the member body at token
 * level, and a bare name there may also denote a field, property or sibling method of the
 * enclosing type — a distinction the token rewrite cannot make. Report the ambiguity
 * instead of silently reading the auxiliary storage. This runs at the type-level
 * expansion, which is the only place the enclosing declaration is available.
 *
 * @param clauses The contract clauses of one callable.
 * @param memberNames Names of the members declared directly on the enclosing type.
 * @param subject Name of the declaration owning the clauses, used in diagnostics.
 */
public func validateVariableMemberNames(clauses: ArrayList<FunctionClause>, memberNames: HashSet<String>,
    subject: String): Unit {
    for (clause in clauses) {
        if (let Variable(variable) <- clause && memberNames.contains(variable.name.name)) {
            diagReport(DiagReportLevel.ERROR, variable.name.tokens,
                "contract variable `${variable.name.name}` on `${subject}` collides with a member of the enclosing type; " +
                "the body rewrite cannot tell them apart, rename one of them",
                "Contract")
        }
    }
}

/// Names used by the clauses of one callable. Names must be unique within one clause
/// kind, while different kinds may share a name.
internal class ContractNames {
    private let requires = HashSet<String>()
    private let ensures = HashSet<String>()
    private let throws = HashSet<String>()
    private let variables = HashSet<String>()

    public func record(clause: FunctionClause, diagnostics: ArrayList<Diagnostic>): Unit {
        match (clause) {
            case FunctionClause.Requires(c) => recordContractName(c.name, requires, diagnostics)
            case FunctionClause.Ensures(c) => recordContractName(c.name, ensures, diagnostics)
            case FunctionClause.Throws(c) => recordContractName(c.name, throws, diagnostics)
            case FunctionClause.Inherit(c) =>
                match (c.target) {
                    case TypeInheritTarget.ByRename(_, newName, _) =>
                        let target = match (c.kind) {
                            case InheritClauseKind.Requires => requires
                            case InheritClauseKind.Ensures => ensures
                            case InheritClauseKind.Throws => throws
                            case InheritClauseKind.Variable => variables
                        }
                        recordContractName(Some(newName), target, diagnostics)
                    case _ => ()
                }
            case FunctionClause.Variable(c) => recordContractName(Some(c.name), variables, diagnostics)
        }
    }
}

/// Require every contract name on one callable to be distinct within its clause kind.
internal func collectContractNames(clauses: ArrayList<FunctionClause>, diagnostics: ArrayList<Diagnostic>): Unit {
    let names = ContractNames()
    for (clause in clauses) {
        names.record(clause, diagnostics)
    }
}

func recordContractName(name: ?IdentifierSyntax, names: HashSet<String>, diagnostics: ArrayList<Diagnostic>): Unit {
    match (name) {
        case Some(label) =>
            if (names.contains(label.name)) {
                diagnostics.add(
                    Diagnostic("duplicate contract name `${label.name}` on the same callable", "Contract",
                        label.tokens))
            } else {
                names.add(label.name)
            }
        case None => ()
    }
}

internal func validateReservedName(name: String, tokens: Tokens): Unit {
    if (name.startsWith("_contract_")) {
        diagReport(DiagReportLevel.ERROR, tokens,
            "the `_contract_` prefix is reserved for generated contract bindings; choose another name", "Contract")
    }
    if (name.startsWith("_abs_")) {
        diagReport(DiagReportLevel.ERROR, tokens,
            "the `_abs_` prefix is reserved for generated contract storage; choose another name", "Contract")
    }
}
