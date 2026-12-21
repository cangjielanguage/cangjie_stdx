/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.chir

import std.deriving.*
import stdx.chir.to_string_macro.*

@Derive[Equatable]
@CHIREnumToString
/**
 * Overflow handling strategy used by arithmetic expressions.
 */
public enum OverflowStrategy {
    | NA
    | Wrapping
    | Throwing
    | Saturating
    | ...
}

@Derive[Equatable]
@CHIREnumToString
internal enum ExprKind {
    Invalid |

    // terminator
    Goto | Branch | MultiBranch | Exit | Exclave |
    TryApply | TryInvoke | TryIntrinsic |
    RaiseException | TrySpawn | TryNumericCast |
    TryAllocate | TryRawArrayAllocate | TryVArrayBuilder |
    TryNeg | TryAdd | TrySub | TryMul | TryDiv | TryMod | TryExp | TryLShift | TryRShift |

    // unary expr
    Neg | Not | BitNot |

    // binary expr
    Add | Sub | Mul | Div | Mod | Exp |
    LShift | RShift | BitAnd | BitOr | BitXor |
    LT | GT | LE | GE | Equal | NotEqual |
    And | Or |

    // type cast
    StaticCast | Box | UnboxToValue | UnboxToRef | NumericCast | CastToConcrete | CastToGeneric |

    // memory expr
    Allocate | Load | Store | GetElementByName | GetElementRef | StoreElementByName | StoreElementRef | Field | FieldByName |

    // array
    RawArrayAllocate | RawArrayLiteralInit | RawArrayInitByValue |
    VArrayExpr | VArrayBuilder |

    // others
    Constant | Debug | Tuple | InstanceOf | GetException | Spawn | Lambda | GetInstantiateValue |
    Apply | Invoke | Intrinsic | GetRtti | GetRttiStatic | StartRegion | EndRegion

    internal func isBinary(): Bool {
        match (this) {
            case Add | Sub | Mul | Div | Mod | Exp |
            LShift | RShift | BitAnd | BitOr | BitXor |
            LT | GT | LE | GE | Equal | NotEqual |
            And | Or |
            TryAdd | TrySub | TryMul | TryDiv | TryMod | TryExp |
            TryLShift | TryRShift => true
            case _ => false
        }
    }

    internal func isBitwiseOperator(): Bool {
        match (this) {
            case LShift | RShift | BitAnd | BitOr | BitXor |
            TryLShift | TryRShift => true
            case _ => false
        }
    }

    internal func isComparisonOperator(): Bool {
        match (this) {
            case LT | GT | LE | GE | Equal | NotEqual => true
            case _ => false
        }
    }

    internal func isLogicalOperator(): Bool {
        match (this) {
            case And | Or => true
            case _ => false
        }
    }

    internal func isMathematicalOperator(): Bool {
        match (this) {
            case Add | Sub | Mul | Div | Mod | Exp |
            TryAdd | TrySub | TryMul | TryDiv | TryMod | TryExp => true
            case _ => false
        }
    }

    internal func isTerminator(): Bool {
        match (this) {
            case Goto
                | Branch
                | MultiBranch
                | Exit
                | Exclave
                | TryApply
                | TryInvoke
                | TryIntrinsic
                | RaiseException
                | TrySpawn
                | TryNumericCast
                | TryAllocate
                | TryRawArrayAllocate
                | TryVArrayBuilder
                | TryNeg
                | TryAdd
                | TrySub
                | TryMul
                | TryDiv
                | TryMod
                | TryExp
                | TryLShift
                | TryRShift => true
            case _ => false
        }
    }

    internal func isUnary(): Bool {
        match (this) {
            case Neg | Not | BitNot | TryNeg => true
            case _ => false
        }
    }
}

@Derive[Equatable]
@CHIREnumToString
/**
 * Unary operator category in CHIR.
 */
public enum UnaryExprKind {
    Neg | Not | BitNot |
    ...

    /**
     * Converts unary kind to concrete expression kind.
     * @param isTry Whether to generate try-form kind.
     * @return The corresponding ExprKind value.
     */
    internal func toExprKind(isTry: Bool): ExprKind {
        match (this) {
            case Neg => if (isTry) {ExprKind.TryNeg} else {ExprKind.Neg}
            case Not => ExprKind.Not
            case BitNot => ExprKind.BitNot
            case _ => throw CHIRException("UnaryExprKind: Unknown unary expression kind.")
        }
    }
}

@Derive[Equatable]
@CHIREnumToString
/**
 * Binary operator category in CHIR.
 */
public enum BinaryExprKind {
    // mathematical operators
    Add | Sub | Mul | Div | Mod | Exp |
    // bitwise operators
    LShift | RShift | BitAnd | BitOr | BitXor |
    // comparison operators
    LT | GT | LE | GE | Equal | NotEqual |
    // logical operators
    And | Or |
    ...

    /**
     * Converts binary kind to concrete expression kind.
     * @param isTry Whether to generate try-form kind.
     * @return The corresponding ExprKind value.
     */
    internal func toExprKind(isTry: Bool): ExprKind {
        match (this) {
            case Add => if (isTry) {ExprKind.TryAdd} else {ExprKind.Add}
            case Sub => if (isTry) {ExprKind.TrySub} else {ExprKind.Sub}
            case Mul => if (isTry) {ExprKind.TryMul} else {ExprKind.Mul}
            case Div => if (isTry) {ExprKind.TryDiv} else {ExprKind.Div}
            case Mod => if (isTry) {ExprKind.TryMod} else {ExprKind.Mod}
            case Exp => if (isTry) {ExprKind.TryExp} else {ExprKind.Exp}
            case LShift => if (isTry) {ExprKind.TryLShift} else {ExprKind.LShift}
            case RShift => if (isTry) {ExprKind.TryRShift} else {ExprKind.RShift}
            case BitAnd => ExprKind.BitAnd
            case BitOr => ExprKind.BitOr
            case BitXor => ExprKind.BitXor
            case LT => ExprKind.LT
            case GT => ExprKind.GT
            case LE => ExprKind.LE
            case GE => ExprKind.GE
            case Equal => ExprKind.Equal
            case NotEqual => ExprKind.NotEqual
            case And => ExprKind.And
            case Or => ExprKind.Or
            case _ => throw CHIRException("BinaryExprKind: Unknown binary expression kind.")
        }
    }
}

@Derive[Equatable]
@CHIREnumToString
internal enum IntrinsicKind {
    NotIntrinsic |
    NotImplemented |
    ArrayInit |
    SizeOf |
    AlignOf |
    ArrayAcquireRawData |
    ArrayReleaseRawData |
    ArrayBuiltInCopyTo |
    ArrayGet |
    ArraySet |
    ArrayGetUnchecked |
    ArrayGetRefUnchecked |
    ArraySetUnchecked |
    ArraySize |
    ArrayClone |
    ArraySliceInit |
    ArraySlice |
    ArraySliceRawArray |
    ArraySliceStart |
    ArraySliceSize |
    ArraySliceGetElement |
    ArraySliceGetElementUnchecked |
    ArraySliceSetElement |
    ArraySliceSetElementUnchecked |
    FillInStackTrace |
    DecodeStackTrace |
    DumpCurrentThreadInfo |
    DumpAllThreadsInfo |
    Chr |
    Ord |
    CPointerGetPointerAddress |
    CPointerInit0 |
    CPointerInit1 |
    CPointerRead |
    CPointerWrite |
    CPointerAdd |
    CStringInit |
    CStringConvertCstrToPtr |
    InoutParam |
    RegisterWatchedObject |
    ObjectRefeq |
    RawArrayRefeq |
    FuncRefeq |
    ObjectZeroValue |
    InvokeGc |
    SetGcThreshold |
    DumpCjHeapData |
    GetGcCount |
    GetGcTimeUs |
    GetGcFreedSize |
    StartCjCpuProfiling |
    StopCjCpuProfiling |
    BlackBox |
    GetMaxHeapSize |
    GetAllocateHeapSize |
    GetRealHeapSize |
    GetThreadNumber |
    GetBlockingThreadNumber |
    GetNativeThreadNumber |
    VArraySet |
    VArrayGet |
    FutureInit |
    FutureIsComplete |
    FutureWait |
    FutureNotifyAll |
    IsThreadObjectInited |
    GetThreadObject |
    SetThreadObject |
    OverflowCheckedAdd |
    OverflowCheckedSub |
    OverflowCheckedMul |
    OverflowCheckedDiv |
    OverflowCheckedMod |
    OverflowCheckedPow |
    OverflowCheckedInc |
    OverflowCheckedDec |
    OverflowCheckedNeg |
    OverflowThrowingAdd |
    OverflowThrowingSub |
    OverflowThrowingMul |
    OverflowThrowingDiv |
    OverflowThrowingMod |
    OverflowThrowingPow |
    OverflowThrowingInc |
    OverflowThrowingDec |
    OverflowThrowingNeg |
    OverflowSaturatingAdd |
    OverflowSaturatingSub |
    OverflowSaturatingMul |
    OverflowSaturatingDiv |
    OverflowSaturatingMod |
    OverflowSaturatingPow |
    OverflowSaturatingInc |
    OverflowSaturatingDec |
    OverflowSaturatingNeg |
    OverflowWrappingAdd |
    OverflowWrappingSub |
    OverflowWrappingMul |
    OverflowWrappingDiv |
    OverflowWrappingMod |
    OverflowWrappingPow |
    OverflowWrappingInc |
    OverflowWrappingDec |
    OverflowWrappingNeg |
    VectorCompare32 |
    VectorIndexByte32 |
    CjCoreCanUseSimd |
    CjTlsDynSetSessionCallback |
    CjTlsDynSslInit |
    ReflectionIntrinsicStartFlag |
    IsInterface |
    IsClass |
    IsPrimitive |
    IsStruct |
    IsGeneric |
    GetOrCreateTypeInfoForReflect |
    GetTypeTemplate |
    CheckMethodActualArgs |
    MethodEntrypointIsNull |
    IsRelectUnsupportedType |
    GetTypeForAny |
    GetTypeByMangledName |
    GetTypeName |
    GetTypeByQualifiedName |
    GetTypeQualifiedNameLength |
    GetTypeQualifiedName |
    GetNumOfInterface |
    GetInterface |
    IsSubtype |
    GetTypeInfoModifier |
    GetTypeInfoAnnotations |
    GetObjClass |
    GetSuperTypeInfo |
    GetNumOfInstanceMethodInfos |
    GetInstanceMethodInfo |
    GetNumOfStaticMethodInfos |
    GetStaticMethodInfo |
    GetMethodName |
    GetMethodReturnType |
    GetMethodModifier |
    GetMethodAnnotations |
    ApplyCjMethod |
    ApplyCjStaticMethod |
    ApplyCjGenericMethod |
    ApplyCjGenericStaticMethod |
    GetNumOfActualParameters |
    GetNumOfGenericParameters |
    GetActualParameterInfo |
    GetGenericParameterInfo |
    GetNumOfInstanceFieldInfos |
    GetInstanceFieldInfo |
    GetNumOfStaticFieldInfos |
    GetStaticFieldInfo |
    GetStaticFieldName |
    GetStaticFieldType |
    GetStaticFieldAnnotations |
    GetStaticFieldModifier |
    GetFieldValue |
    SetFieldValue |
    GetStaticFieldValue |
    SetStaticFieldValue |
    GetFieldDeclaringType |
    GetParameterIndex |
    GetParameterName |
    GetParameterType |
    GetParameterAnnotations |
    GetRelatedPackageInf |
    GetPackageName |
    GetPackageNumOfTypeInfos |
    GetPackageTypeInfo |
    GetPackageNumOfGlobalMethods |
    GetPackageGlobalMethodInfo |
    GetPackageNumOfGlobalFieldInfos |
    GetPackageGlobalFieldInfo |
    LoadPackage |
    GetPackageByQualifiedName |
    GetPackageVersion |
    GetSubPackages |
    ReflectionIntrinsicEndFlag |
    Sleep |
    SourceFile |
    SourceLine |
    IdentityHashCode |
    IdentityHashCodeForArray |
    AtomicLoad |
    AtomicStore |
    AtomicSwap |
    AtomicCompareAndSwap |
    AtomicFetchAdd |
    AtomicFetchSub |
    AtomicFetchAnd |
    AtomicFetchOr |
    AtomicFetchXor |
    MutexInit |
    CjMutexLock |
    MutexTryLock |
    MutexCheckStatus |
    MutexUnlock |
    WaitQueueInit |
    MonitorInit |
    MoitiorWait |
    MoitiorNotify |
    MoitiorNotifyAll |
    MulticonditionWait |
    MulticonditionNotify |
    MulticonditionNotifyAll |
    CrossAccessBarrier |
    CreateExportHandle |
    GetExportedRef |
    RemoveExportedRef |
    FfiCjAstLex |
    FfiCjAstParseExpr |
    FfiCjAstParseDecl |
    FfiCjAstParsePropMemberDecl |
    FfiCjAstParsePriConstructor |
    FfiCjAstParsePattern |
    FfiCjAstParseType |
    FfiCjAstParseTopLevel |
    FfiCjAstDiagReport |
    FfiCjParentContext |
    FfiCjMacroItemInfo |
    FfiCjGetChildMessages |
    FfiCjCheckAddSpace |
    CgUnsafeBegin |
    CgUnsafeEnd |
    Strlen |
    MemcpyS |
    MemsetS |
    Free |
    Malloc |
    Strcmp |
    Memcmp |
    Strncmp |
    Strcasecmp |
    AtomicInt8Load |
    AtomicInt8Store |
    AtomicInt8Swap |
    AtomicInt8Cas |
    AtomicInt8FetchAdd |
    AtomicInt8FetchSub |
    AtomicInt8FetchAnd |
    AtomicInt8FetchOr |
    AtomicInt8FetchXor |
    AtomicInt16Load |
    AtomicInt16Store |
    AtomicInt16Swap |
    AtomicInt16Cas |
    AtomicInt16FetchAdd |
    AtomicInt16FetchSub |
    AtomicInt16FetchAnd |
    AtomicInt16FetchOr |
    AtomicInt16FetchXor |
    AtomicInt32Load |
    AtomicInt32Store |
    AtomicInt32Swap |
    AtomicInt32Cas |
    AtomicInt32FetchAdd |
    AtomicInt32FetchSub |
    AtomicInt32FetchAnd |
    AtomicInt32FetchOr |
    AtomicInt32FetchXor |
    AtomicInt64Load |
    AtomicInt64Store |
    AtomicInt64Swap |
    AtomicInt64Cas |
    AtomicInt64FetchAdd |
    AtomicInt64FetchSub |
    AtomicInt64FetchAnd |
    AtomicInt64FetchOr |
    AtomicInt64FetchXor |
    AtomicUint8Load |
    AtomicUint8Store |
    AtomicUint8Swap |
    AtomicUint8Cas |
    AtomicUint8FetchAdd |
    AtomicUint8FetchSub |
    AtomicUint8FetchAnd |
    AtomicUint8FetchOr |
    AtomicUint8FetchXor |
    AtomicUint16Load |
    AtomicUint16Store |
    AtomicUint16Swap |
    AtomicUint16Cas |
    AtomicUint16FetchAdd |
    AtomicUint16FetchSub |
    AtomicUint16FetchAnd |
    AtomicUint16FetchOr |
    AtomicUint16FetchXor |
    AtomicUint32Load |
    AtomicUint32Store |
    AtomicUint32Swap |
    AtomicUint32Cas |
    AtomicUint32FetchAdd |
    AtomicUint32FetchSub |
    AtomicUint32FetchAnd |
    AtomicUint32FetchOr |
    AtomicUint32FetchXor |
    AtomicUint64Load |
    AtomicUint64Store |
    AtomicUint64Swap |
    AtomicUint64Cas |
    AtomicUint64FetchAdd |
    AtomicUint64FetchSub |
    AtomicUint64FetchAnd |
    AtomicUint64FetchOr |
    AtomicUint64FetchXor |
    AtomicBoolLoad |
    AtomicBoolStore |
    AtomicBoolSwap |
    AtomicBoolCas |
    AtomicReferenceBaseLoad |
    AtomicReferenceBaseStore |
    AtomicReferenceBaseSwap |
    AtomicReferenceBaseCas |
    AtomicOptionReferenceLoad |
    AtomicOptionReferenceStore |
    AtomicOptionReferenceSwap |
    AtomicOptionReferenceCas |
    BeginCatch |
    Abs |
    Fabs |
    Floor |
    Ceil |
    Trunc |
    Sin |
    Cos |
    Exp |
    Exp2 |
    Log |
    Log2 |
    Log10 |
    Sqrt |
    Round |
    Pow |
    Powi |
    BitCast |
    Preinitialize |
    ObjectAs |
    IsNull |
    GetTypeForTypeParameter |
    IsSubtypeTypes
}

@Derive[Equatable]
@CHIREnumToString
internal enum SourceExpr {
    | IfExpr
    | WhileExpr
    | DoWhileExpr
    | MatchExpr
    | IfLetOrWhileLet
    | Quest
    | Binary
    | ForInExpr
    | MatchCase
    | Other
}

sealed abstract class Expression <: Base & ToString & Hashable & Equatable<Expression> {
    internal var _blockGroups = ArrayList<BlockGroup>()
    internal var _kind: ExprKind
    internal var _operands: ArrayList<Value>
    internal var _owner: ?Block = None
    internal var _result: ?LocalVar = None

    /**
     * Child block groups attached to this expression.
     * @type { Array<BlockGroup> }
     */
    public prop blockGroups: Array<BlockGroup> {
        get() {
            return _blockGroups.toArray()
        }
    }

    /**
     * Ordered operand list of this expression.
     * @type { Array<Value> }
     */
    public prop operands: Array<Value> {
        get() {
            return _operands.toArray()
        }
    }

    /**
     * Owner block containing this expression.
     * @type { Block }
     */
    public prop owner: Block {
        get() {
            if (let Some(b) <- _owner) {
                return b
            } else {
                throw CHIRException("Expression owner is not set.")
            }
        }
    }

    /**
     * Result local variable produced by this expression.
     * @type { LocalVar }
     */
    public prop result: LocalVar {
        get() {
            return _result.getOrThrow()
        }
    }

    /**
     * Successor blocks referenced by block operands.
     * @type { Array<Block> }
     */
    public prop successors: Array<Block> {
        get() {
            let blocks = ArrayList<Block>()
            for (op in _operands) {
                if (let Some(b) <- (op as Block)) {
                    blocks.add(b)
                }
            }
            return blocks.toArray()
        }
    }

    /**
     * Top-level function where this expression belongs.
     * @type { Function }
     */
    public prop topLevelFunc: Function {
        get() {
            return owner.topLevelFunc
        }
    }

    internal init(kind: ExprKind) {
        this._kind = kind
        this._operands = ArrayList<Value>()
    }

    internal init(kind: ExprKind, operands: ArrayList<Value>) {
        this._kind = kind
        this._operands = operands.clone()
    }

    /**
     * Destroys this expression and detaches all ownership/use relations.
     * @param removeFromOwner Whether to remove this expression from its owning block's
     *        `exprs` list. Defaults to `true`. Pass `false` when the owner clears its
     *        list itself during cascading destruction.
     */
    public func destroySelf(removeFromOwner!: Bool = true): Unit {
        // Clear operands first so Value.removeUser will actually detach us.
        let ops = _operands.toArray()
        _operands.clear()
        for (op in ops) {
            op.removeUser(this)
        }
        for (blockGroup in _blockGroups) {
            blockGroup.destroySelf(removeFromOwner: false)
        }
        _blockGroups.clear()
        if (removeFromOwner) {
            owner._exprs.removeIf({ e => e == this })
        }
        _kind = ExprKind.Invalid
    }

    /**
     * Prints this expression via toString.
     */
    public func dump(): Unit {
        println(toString())
    }

    /**
     * Checks whether this expression carries normal/error branch operands.
     * @return true if this expression has exception branch targets, otherwise false.
     */
    public func hasExceptionBranch(): Bool {
        match (_kind) {
            case TryApply
                | TryInvoke
                | TryIntrinsic
                | TrySpawn
                | TryNumericCast
                | TryAllocate
                | TryRawArrayAllocate
                | TryVArrayBuilder
                | TryNeg
                | TryAdd
                | TrySub
                | TryMul
                | TryDiv
                | TryMod
                | TryExp
                | TryLShift
                | TryRShift => true
            case _ => false
        }
    }

    /**
     * Computes hash code based on result value.
     * @return The hash code value.
     */
    public func hashCode(): Int64 {
        return if (let Some(v) <- _result) { v.hashCode() } else { 0 }
    }

    /**
     * Checks whether this expression is a terminator.
     * @return true when terminator, otherwise false.
     */
    public func isTerminator(): Bool {
        return _kind.isTerminator()
    }

    public func isLambda(): Bool {
        return _kind == ExprKind.Lambda
    }

    public func isExit(): Bool {
        return _kind == ExprKind.Exit
    }

    /**
     * Moves this expression right after another expression.
     * @param other Anchor expression.
     */
    public func moveAfter(other: Expression): Unit {
        assert(!other.isTerminator(), "An expression cannot be moved behind a terminator expression.")
        if (this == other) {
            return
        }
        // 1. remove current expr from parent block
        this.owner._exprs.removeIf({ e => e == this })

        // 2. update successor's predecessors for the old owner
        unlinkFromSuccessorsPredecessors()

        // 3. get offset
        var index = -1
        for (i in 0..other.owner._exprs.size) {
            if (other.owner._exprs[i] == other) {
                index = i
                break
            }
        }
        assert(index != -1, "Target expression '${other.toString()}' was not found in block '${other.owner.toString()}'.")

        // 4. insert current expr after `other`
        other.owner._exprs.add(this, at: index + 1)

        // 5. update current expr's owner
        this._owner = other.owner

        // 6. register this terminator under the new owner in successors' predecessors
        other.owner.linkTerminatorPredecessors(this)

        // 7. update current expr's result identifier
        if (let Some(v) <- _result) {
            updateLocalVarIdAndHashCode(v)
        }
    }

    /**
     * Moves this expression right before another expression.
     * @param other Anchor expression.
     */
    public func moveBefore(other: Expression): Unit {
        assert(!this.isTerminator(), "A terminator expression cannot be moved in front of another expression.")
        if (this == other) {
            return
        }
        // 1. remove current expr from parent block
        this.owner._exprs.removeIf({ e => e == this })

        // 2. get offset
        var index = -1
        for (i in 0..other.owner._exprs.size) {
            if (other.owner._exprs[i] == other) {
                index = i
                break
            }
        }
        assert(index != -1, "Target expression '${other.toString()}' was not found in block '${other.owner.toString()}'.")

        // 3. insert current expr before `other`
        other.owner._exprs.add(this, at: index)

        // 4. update current expr's owner
        this._owner = other.owner

        // 5. update current expr's result identifier
        if (let Some(v) <- _result) {
            updateLocalVarIdAndHashCode(v)
        }
    }

    public func replaceOperand(operand: Value, other: Value): Unit {
        if (operand == other) {
            return
        }
        for (i in 0.._operands.size) {
            if (_operands[i] == operand) {
                _operands[i] = other
                other.addUser(this)
                operand.removeUser(this)
            }
        }
    }

    // Remove this expression's owner from each successor's predecessor list.
    // Used when relocating a terminator without changing its operands/users.
    internal func unlinkFromSuccessorsPredecessors(): Unit {
        if (!isTerminator()) {
            return
        }
        if (let Some(bb) <- _owner) {
            for (successor in successors) {
                successor._predecessors.removeIf({ p => p == bb })
            }
        }
    }

    /**
     * Builds the display string for this expression.
     * @return Human-readable expression text.
     */
    public open func toString(): String {
        let res = StringBuilder()
        if (let Some(v) <- _result) {
            res.append(localVarResultToString(v))
        }
        res.append(kindToString() + "(" + operandsToString() + ")")
        res.append(getCommentString())
        return res.toString()
    }

    public func tryGetResult(): Option<LocalVar> {
        return _result
    }

    protected open func getExtraCommentString(): String {
        return ""
    }

    protected open func operandsToString(): String {
        return baseOpsToString()
    }

    internal func addOperandUsers(): Unit {
        for (op in _operands) {
            op.addUser(this)
        }
    }

    internal func addBlockGroup(v: BlockGroup) {
        _blockGroups.add(v)
        v.addUser(this)
    }

    internal func baseOpsToString(): String {
        return valueIdVecToString("", _operands, "", hasExceptionBranch())
    }

    internal func getCommentString(): String {
        var comments = ArrayList<String>()
        if (let c <- baseCommentToString() && !c.isEmpty()) {
            comments.add(c)
        }
        if (let c <- getExtraCommentString() && !c.isEmpty()) {
            comments.add(c)
        }
        if (comments.isEmpty()) {
            return ""
        }
        return " // " + String.join(comments.toArray(), delimiter: ", ")
    }

    internal func kindToString(): String {
        if (let Some(intrinsic) <- (this as IntrinsicBase)) {
            return "Intrinsic/" + intrinsic._calleeKind.toString()
        }
        return this._kind.toString()
    }

    /**
     * Compares expression references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: Expression): Bool {
        return refEq(this, other)
    }
}

sealed abstract class AllocateBase <: Expression & Equatable<AllocateBase> {
    internal let _allocatedType: Type

    /**
     * Type being allocated by this expression.
     * @type { Type }
     */
    public prop allocatedType: Type {
        get() {
            return _allocatedType
        }
    }

    internal init(kind: ExprKind, allocatedType: Type) {
        super(kind)
        this._allocatedType = allocatedType
    }

    protected override func operandsToString(): String {
        var res = _allocatedType.toString()
        if (let temp <- baseOpsToString() && !temp.isEmpty()) {
            res += ", " + temp
        }
        return res
    }

    /**
     * Compares allocate-base expression references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: AllocateBase): Bool {
        return refEq(this, other)
    }
}

/**
 * Allocate expression without exception branch.
 */
public class Allocate <: AllocateBase & Equatable<Allocate> {
    internal init(allocatedType: Type) {
        super(ExprKind.Allocate, allocatedType)
        addOperandUsers()
    }

    /**
     * Creates an allocate expression.
     * @param allocatedType Allocated type.
     * @return The created Allocate expression.
     */
    public static func create(allocatedType: Type): Allocate {
        let expr = Allocate(allocatedType)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(RefType.get(allocatedType), expr)
        expr._result = result
        return expr
    }

    /**
     * Compares Allocate references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: Allocate): Bool {
        return refEq(this, other)
    }
}

/**
 * Allocate expression with normal/error branch outputs.
 */
public class TryAllocate <: AllocateBase & Equatable<TryAllocate> {
    /**
     * Error branch target block.
     * @type { Block }
     */
    public prop errorBranch: Block {
        get() {
            assert(operands.size == 2, "TryAllocate error branch is not set.")
            if (let Some(b) <- (operands[operands.size - 1] as Block)) {
                return b
            }
            throw CHIRException("TryAllocate error branch operand '${operands[operands.size - 1].toString()}' is not a block.")
        }
    }

    /**
     * Normal branch target block.
     * @type { Block }
     */
    public prop normalBranch: Block {
        get() {
            assert(operands.size == 2, "TryAllocate normal branch is not set.")
            if (let Some(b) <- (operands[operands.size - 2] as Block)) {
                return b
            }
            throw CHIRException("TryAllocate normal branch operand '${operands[operands.size - 2].toString()}' is not a block.")
        }
    }

    internal init(allocatedType: Type, normal: Block, err: Block) {
        super(ExprKind.TryAllocate, allocatedType)
        _operands.add(normal)
        _operands.add(err)
        addOperandUsers()
    }

    /**
     * Creates a try-allocate expression.
     * @param allocatedType Allocated type.
     * @param normal Normal branch block.
     * @param err Error branch block.
     * @return The created TryAllocate expression.
     */
    public static func create(allocatedType: Type, normal: Block, err: Block): TryAllocate {
        let expr = TryAllocate(allocatedType, normal, err)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(RefType.get(allocatedType), expr)
        expr._result = result
        return expr
    }

    /**
     * Compares TryAllocate references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: TryAllocate): Bool {
        return refEq(this, other)
    }
}

sealed abstract class BinaryExpressionBase <: Expression & Equatable<BinaryExpressionBase> {
    internal var _overflow: OverflowStrategy

    /**
     * Overflow strategy used by this binary expression.
     * @type { OverflowStrategy }
     */
    public mut prop overflow: OverflowStrategy {
        get() {
            return _overflow
        }
        set(v) {
            _overflow = v
        }
    }

    internal init(kind: ExprKind, leftOp: Value, rightOp: Value) {
        super(kind, ArrayList<Value>([leftOp, rightOp]))
        this._overflow = OverflowStrategy.NA
    }

    protected override func getExtraCommentString(): String {
        if (_overflow != OverflowStrategy.NA) {
            return "Overflow: " + _overflow.toString()
        }
        return ""
    }

    /**
     * Compares binary-base expression references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: BinaryExpressionBase): Bool {
        return refEq(this, other)
    }
}

/**
 * Regular binary expression.
 */
public class BinaryExpression <: BinaryExpressionBase & Equatable<BinaryExpression> {
    internal init(kind: ExprKind, leftOp: Value, rightOp: Value) {
        super(kind, leftOp, rightOp)
        addOperandUsers()
    }

    /**
     * Creates a binary expression.
     * @param kind Binary operator kind.
     * @param leftOp Left operand.
     * @param rightOp Right operand.
     * @return The created BinaryExpression.
     */
    public static func create(kind: BinaryExprKind, leftOp: Value, rightOp: Value): BinaryExpression {
        let exprKind = kind.toExprKind(false)
        if (!exprKind.isBinary() || exprKind.isTerminator()) {
            throw CHIRException("BinaryExpression.create: Invalid kind '${kind.toString()}'.")
        }
        let expr = BinaryExpression(exprKind, leftOp, rightOp)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        // Comparison / logical operators yield Bool; arithmetic and bitwise keep the LHS type.
        let retType = if (exprKind.isComparisonOperator() || exprKind.isLogicalOperator()) {
            BoolType.get()
        } else {
            leftOp.ty
        }
        let result = LocalVar(retType, expr)
        expr._result = result
        return expr
    }

    /**
     * Compares BinaryExpression references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: BinaryExpression): Bool {
        return refEq(this, other)
    }
}

/**
 * Binary expression with normal/error branch outputs.
 */
public class TryBinaryExpression <: BinaryExpressionBase & Equatable<TryBinaryExpression> {
    /**
     * Error branch target block.
     * @type { Block }
     */
    public prop errorBranch: Block {
        get() {
            assert(operands.size == 4, "TryBinaryExpression error branch is not set.")
            if (let Some(b) <- (operands[operands.size - 1] as Block)) {
                return b
            }
            throw CHIRException("TryBinaryExpression error branch operand '${operands[operands.size - 1].toString()}' is not a block.")
        }
    }

    /**
     * Normal branch target block.
     * @type { Block }
     */
    public prop normalBranch: Block {
        get() {
            assert(operands.size == 4, "TryBinaryExpression normal branch is not set.")
            if (let Some(b) <- (operands[operands.size - 2] as Block)) {
                return b
            }
            throw CHIRException("TryBinaryExpression normal branch operand '${operands[operands.size - 2].toString()}' is not a block.")
        }
    }

    internal init(kind: ExprKind, leftOp: Value, rightOp: Value, normal: Block, err: Block) {
        super(kind, leftOp, rightOp)
        _operands.add(normal)
        _operands.add(err)
        this._overflow = OverflowStrategy.Throwing
        addOperandUsers()
    }

    /**
     * Creates a try-binary expression.
     * @param kind Binary operator kind.
     * @param leftOp Left operand.
     * @param rightOp Right operand.
     * @param normal Normal branch block.
     * @param err Error branch block.
     * @return The created TryBinaryExpression.
     */
    public static func create(kind: BinaryExprKind, leftOp: Value, rightOp: Value, normal: Block, err: Block): TryBinaryExpression {
        let baseKind = kind.toExprKind(true)
        if (!baseKind.isBinary() || !baseKind.isTerminator()) {
            throw CHIRException("TryBinaryExpression.create: Try form is not supported for '${kind.toString()}'.")
        }
        let expr = TryBinaryExpression(baseKind, leftOp, rightOp, normal, err)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(leftOp.ty, expr)
        expr._result = result
        return expr
    }

    /**
     * Compares TryBinaryExpression references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: TryBinaryExpression): Bool {
        return refEq(this, other)
    }
}

/**
 * Conditional branch terminator.
 */
public class Branch <: Expression & Equatable<Branch> {
    internal var _sourceExpr: SourceExpr = SourceExpr.Other

    /**
     * Condition value used by the branch.
     * @type { Value }
     */
    public prop condition: Value {
        get() {
            assert(!operands.isEmpty(), "Branch condition is not set.")
            return operands[0]
        }
    }

    /**
     * Target block when condition is false.
     * @type { Block }
     */
    public prop falseTarget: Block {
        get() {
            assert(operands.size == 3, "Branch false target is not set.")
            if (let Some(b) <- (operands[2] as Block)) {
                return b
            }
            throw CHIRException("Branch false target operand at index 2 is not a block.")
        }
    }

    /**
     * Target block when condition is true.
     * @type { Block }
     */
    public prop trueTarget: Block {
        get() {
            assert(operands.size == 3, "Branch true target is not set.")
            if (let Some(b) <- (operands[1] as Block)) {
                return b
            }
            throw CHIRException("Branch true target operand at index 1 is not a block.")
        }
    }

    internal init(condition: Value, trueTarget: Block, falseTarget: Block) {
        super(ExprKind.Branch, ArrayList<Value>([condition]))
        _operands.add(trueTarget)
        _operands.add(falseTarget)
        addOperandUsers()
    }

    /**
     * Creates a branch expression.
     * @param condition Condition value.
     * @param trueTarget True branch target block.
     * @param falseTarget False branch target block.
     * @return The created Branch expression.
     */
    public static func create(condition: Value, trueTarget: Block, falseTarget: Block): Branch {
        let expr = Branch(condition, trueTarget, falseTarget)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        return expr
    }

    protected override func getExtraCommentString(): String {
        return "sourceExpr: " + _sourceExpr.toString()
    }

    /**
     * Compares Branch references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: Branch): Bool {
        return refEq(this, other)
    }
}

/**
 * Literal constant expression.
 */
public class Constant <: Expression & Equatable<Constant> {
    internal init(val: LiteralValue) {
        super(ExprKind.Constant, ArrayList<Value>([val]))
        addOperandUsers()
    }

    /**
     * Creates a constant expression.
     * @param val Literal value.
     * @return The created Constant expression.
     */
    public static func create(val: LiteralValue): Constant {
        let expr = Constant(val)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(val.ty, expr)
        expr._result = result
        return expr
    }

    /**
     * Compares Constant references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: Constant): Bool {
        return refEq(this, other)
    }
}

/**
 * Debug marker expression that keeps source mapping info.
 */
public class Debug <: Expression & Equatable<Debug> {
    internal let _srcCodeName: String

    /**
     * Source-level debug name.
     * @type { String }
     */
    public prop srcCodeName: String {
        get() {
            return _srcCodeName
        }
    }

    internal init(location: Value, srcName: String) {
        super(ExprKind.Debug, ArrayList<Value>([location]))
        this._srcCodeName = srcName
        addOperandUsers()
    }

    /**
     * Creates a debug expression.
     * @param location Location value used for debug mapping.
     * @param srcName Source name displayed for debugging.
     * @return The created Debug expression.
     */
    public static func create(location: Value, srcName: String): Debug {
        let expr = Debug(location, srcName)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(UnitType.get(), expr)
        expr._result = result
        return expr
    }

    protected override func operandsToString(): String {
        return baseOpsToString() + ", " + _srcCodeName
    }

    /**
     * Compares Debug references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: Debug): Bool {
        return refEq(this, other)
    }
}

/**
 * Function exit terminator.
 */
public class Exit <: Expression & Equatable<Exit> {
    internal init() {
        super(ExprKind.Exit)
        addOperandUsers()
    }

    /**
     * Creates an exit expression.
     * @return The created Exit expression.
     */
    public static func create(): Exit {
        let expr = Exit()
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        return expr
    }

    /**
     * Compares Exit references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: Exit): Bool {
        return refEq(this, other)
    }
}

/**
 * Exclave terminator with an isolated body block group.
 */
public class Exclave <: Expression & Equatable<Exclave> {
    internal init() {
        super(ExprKind.Exclave)
        addOperandUsers()
    }

    /**
     * Gets the `body` property.
     * @type { BlockGroup }
     */
    public prop body: BlockGroup {
        get() {
            assert(!_blockGroups.isEmpty(), "Exclave: body is not set")
            return _blockGroups[0]
        }
    }

    /**
     * Creates an exclave terminator.
     * @return The created Exclave expression.
     */
    public static func create(): Exclave {
        Exclave()
    }

    /**
     * Initializes the exclave body block group.
     */
    public func initBody(): Unit {
        let bodyId = topLevelFunc.generateBlockGroupId().toString()
        let body = BlockGroup(bodyId, this)
        body._attributes.setAttr(Attribute.PluginAdded, true)
        addBlockGroup(body)
        let bb = body.appendBlock()
        body.setEntryBlock(bb)
    }

    /**
     * Compares Exclave references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: Exclave): Bool {
        return refEq(this, other)
    }
}

/**
 * Marks the start of a memory region.
 */
public class StartRegion <: Expression & Equatable<StartRegion> {
    internal init() {
        super(ExprKind.StartRegion)
        addOperandUsers()
    }

    /**
     * Creates a start-region marker expression.
     * @param retTy Result type, typically Unit.
     * @return The created StartRegion expression.
     */
    public static func create(retTy: Type): StartRegion {
        let expr = StartRegion()
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    /**
     * Compares StartRegion references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: StartRegion): Bool {
        return refEq(this, other)
    }
}

/**
 * Marks the end of a memory region.
 */
public class EndRegion <: Expression & Equatable<EndRegion> {
    internal init() {
        super(ExprKind.EndRegion)
        addOperandUsers()
    }

    /**
     * Creates an end-region marker expression.
     * @param retTy Result type, typically Unit.
     * @return The created EndRegion expression.
     */
    public static func create(retTy: Type): EndRegion {
        let expr = EndRegion()
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    /**
     * Compares EndRegion references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: EndRegion): Bool {
        return refEq(this, other)
    }
}

/**
 * Field access expression by numeric path.
 */
public class Field <: Expression & Equatable<Field> {
    internal let _path: ArrayList<UInt64>

    /**
     * Field index path.
     * @type { Array<UInt64> }
     */
    public prop path: Array<UInt64> {
        get() {
            return _path.toArray()
        }
    }

    internal init(location: Value, path: ArrayList<UInt64>) {
        super(ExprKind.Field, ArrayList<Value>([location]))
        this._path = path.clone()
        addOperandUsers()
    }

    /**
     * Creates a field access expression.
     * @param location Source aggregate value.
     * @param path Field index path.
     * @return The created Field expression.
     */
    public static func create(location: Value, path: ArrayList<UInt64>): Field {
        let expr = Field(location, path)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let retTy = getFieldOfType(location.ty, path.mapTo<Int64>({ i => Int64(i) }))
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    protected override func operandsToString(): String {
        let strArray = ArrayList<String>(_path.size, { i => _path[i].toString() })
        let pathStr = "[" + String.join(strArray.toArray(), delimiter: ", ") + "]"
        return baseOpsToString() + ", path: " + pathStr
    }

    /**
     * Compares Field references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: Field): Bool {
        return refEq(this, other)
    }
}

/**
 * Field access expression by field-name path.
 */
public class FieldByName <: Expression & Equatable<FieldByName> {
    internal let _fieldNames: ArrayList<String>

    /**
     * Field-name path.
     * @type { Array<String> }
     */
    public prop fieldNames: Array<String> {
        get() {
            return _fieldNames.toArray()
        }
    }

    internal init(location: Value, fieldNames: ArrayList<String>) {
        super(ExprKind.FieldByName, ArrayList<Value>([location]))
        this._fieldNames = fieldNames.clone()
        addOperandUsers()
    }

    /**
     * Creates a field-by-name expression.
     * @param location Source aggregate value.
     * @param fieldNames Field-name path.
     * @return The created FieldByName expression.
     */
    public static func create(location: Value, fieldNames: ArrayList<String>): FieldByName {
        let expr = FieldByName(location, fieldNames)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let retTy = getFieldOfType(location.ty, fieldNames)
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    protected override func operandsToString(): String {
        let fieldStr = "[" + String.join(_fieldNames.toArray(), delimiter: ", ") + "]"
        return baseOpsToString() + ", path: " + fieldStr
    }

    /**
     * Compares FieldByName references.
     * @param other Expression to compare.
     * @return true when both references are identical.
     */
    public operator func==(other: FieldByName): Bool {
        return refEq(this, other)
    }
}

sealed abstract class FuncCall <: Expression & Equatable<FuncCall> {
    internal let _instantiatedTypeArgs: ArrayList<Type>
    internal let _objType: ?Type

    /**
     * Gets the `instantiatedTypeArgs` property.
     * @type { Array<Type> }
     */
    public prop instantiatedTypeArgs: Array<Type> {
        get() {
            return _instantiatedTypeArgs.toArray()
        }
    }

    /**
     * Gets the `objType` property.
     * @type { ?Type }
     */
    public prop objType: ?Type {
        get() {
            return _objType
        }
    }

    internal init(kind: ExprKind, funcCallCtx: FuncCallContext) {
        super(kind, funcCallCtx._args)
        this._instantiatedTypeArgs = funcCallCtx._instTypeArgs.clone()
        this._objType = funcCallCtx.objType
    }

    /**
     * Performs the public behavior of `getArgs`.
     * @return The `Array<Value>` result.
     */
    public func getArgs(): Array<Value>

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: FuncCall): Bool {
        return refEq(this, other)
    }
}

sealed abstract class ApplyBase <: FuncCall & Equatable<ApplyBase> {
    internal var _isSuperCall: Bool = false

    /**
     * Whether this apply is a super-call (printed in dumps when true).
     * @type { Bool }
     */
    public prop isSuperCall: Bool {
        get() {
            return _isSuperCall
        }
    }

    /**
     * Gets the `callee` property.
     * @type { Value }
     */
    public prop callee: Value {
        get() {
            assert(!_operands.isEmpty(), "ApplyBase callee is not set.")
            return _operands[0]
        }
    }

    internal init(kind: ExprKind, callee: Value, funcCallCtx: FuncCallContext) {
        super(kind, funcCallCtx)
        _operands.add(callee, at: 0)
    }

    internal static func completeResult(obj: ApplyBase, callee: Value, funcCallCtx: FuncCallContext): Unit {
        if (let Some(ft) <- (callee.ty as FuncType)) {
            let genericRetType = ft.returnType
            let retTy = getInstType(genericRetType, callee, funcCallCtx)
            let result = LocalVar(retTy, obj)
            obj._result = result
        } else {
            throw CHIRException("Cannot create an apply expression because the callee is not a function type.")
        }
    }

    protected override func getExtraCommentString(): String {
        if (_isSuperCall) {
            return "isSuperCall"
        }
        return ""
    }

    protected override func operandsToString(): String {
        let opStr = StringBuilder()
        if (let Some(ty) <- _objType) {
            opStr.append(ty.toString() + "->")
        }
        opStr.append(callee.identifier)
        opStr.append(typeVecToString("<", instantiatedTypeArgs, ">"))
        let ops = _operands[1..]
        if (let temp <- valueIdVecToString("", ops, "", hasExceptionBranch()) && !temp.isEmpty()) {
            opStr.append(", " + temp)
        }
        return opStr.toString()
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: ApplyBase): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of Apply.
 */
public class Apply <: ApplyBase & Equatable<Apply> {
    internal init(callee: Value, funcCallCtx: FuncCallContext) {
        super(ExprKind.Apply, callee, funcCallCtx)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param callee The `callee` parameter.
     * @param funcCallCtx The `funcCallCtx` parameter.
     * @return The `Apply` result.
     */
    public static func create(callee: Value, funcCallCtx: FuncCallContext): Apply {
        let expr = Apply(callee, funcCallCtx)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        completeResult(expr, callee, funcCallCtx)
        return expr
    }

    /**
     * Performs the public behavior of `getArgs`.
     * @return The `Array<Value>` result.
     */
    public override func getArgs(): Array<Value> {
        assert(!operands.isEmpty(), "Apply arguments are not set.")
        return operands[1..].toArray()
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: Apply): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of TryApply.
 */
public class TryApply <: ApplyBase & Equatable<TryApply> {
    /**
     * Gets the `errorBranch` property.
     * @type { Block }
     */
    public prop errorBranch: Block {
        get() {
            assert(operands.size >= 3, "TryApply error branch is not set.")
            if (let Some(b) <- (operands[operands.size - 1] as Block)) {
                return b
            }
            throw CHIRException("TryApply error branch operand '${operands[operands.size - 1].toString()}' is not a block.")
        }
    }

    /**
     * Gets the `normalBranch` property.
     * @type { Block }
     */
    public prop normalBranch: Block {
        get() {
            assert(operands.size >= 3, "TryApply normal branch is not set.")
            if (let Some(b) <- (operands[operands.size - 2] as Block)) {
                return b
            }
            throw CHIRException("TryApply normal branch operand '${operands[operands.size - 2].toString()}' is not a block.")
        }
    }

    internal init(callee: Value, funcCallCtx: FuncCallContext, normal: Block, err: Block) {
        super(ExprKind.TryApply, callee, funcCallCtx)
        _operands.add(normal)
        _operands.add(err)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param callee The `callee` parameter.
     * @param funcCallCtx The `funcCallCtx` parameter.
     * @param normal The `normal` parameter.
     * @param err The `err` parameter.
     * @return The `TryApply` result.
     */
    public static func create(callee: Value, funcCallCtx: FuncCallContext, normal: Block, err: Block): TryApply {
        let expr = TryApply(callee, funcCallCtx, normal, err)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        completeResult(expr, callee, funcCallCtx)
        return expr
    }

    /**
     * Performs the public behavior of `getArgs`.
     * @return The `Array<Value>` result.
     */
    public override func getArgs(): Array<Value> {
        assert(operands.size >= 3, "TryApply arguments are not set.")
        return operands[1..operands.size - 2].toArray()
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: TryApply): Bool {
        return refEq(this, other)
    }
}

sealed abstract class IntrinsicBase <: FuncCall & Equatable<IntrinsicBase> {
    internal let _calleeKind: IntrinsicKind

    internal init(kind: ExprKind, calleeKind: IntrinsicKind, funcCallCtx: FuncCallContext) {
        super(kind, funcCallCtx)
        this._calleeKind = calleeKind
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: IntrinsicBase): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of Intrinsic.
 */
public class Intrinsic <: IntrinsicBase & Equatable<Intrinsic> {
    internal init(calleeKind: IntrinsicKind, funcCallCtx: FuncCallContext) {
        super(ExprKind.Intrinsic, calleeKind, funcCallCtx)
        addOperandUsers()
    }

    internal static func create(retTy: Type, calleeKind: IntrinsicKind, funcCallCtx: FuncCallContext): Intrinsic {
        let expr = Intrinsic(calleeKind, funcCallCtx)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `getArgs`.
     * @return The `Array<Value>` result.
     */
    public override func getArgs(): Array<Value> {
        return operands.toArray()
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: Intrinsic): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of TryIntrinsic.
 */
public class TryIntrinsic <: IntrinsicBase & Equatable<TryIntrinsic> {
    /**
     * Gets the `errorBranch` property.
     * @type { Block }
     */
    public prop errorBranch: Block {
        get() {
            assert(operands.size >= 2, "TryIntrinsic error branch is not set.")
            if (let Some(b) <- (operands[operands.size - 1] as Block)) {
                return b
            }
            throw CHIRException("TryIntrinsic error branch operand '${operands[operands.size - 1].toString()}' is not a block.")
        }
    }

    /**
     * Gets the `normalBranch` property.
     * @type { Block }
     */
    public prop normalBranch: Block {
        get() {
            assert(operands.size >= 2, "TryIntrinsic normal branch is not set.")
            if (let Some(b) <- (operands[operands.size - 2] as Block)) {
                return b
            }
            throw CHIRException("TryIntrinsic normal branch operand '${operands[operands.size - 2].toString()}' is not a block.")
        }
    }

    internal init(calleeKind: IntrinsicKind, funcCallCtx: FuncCallContext, normal: Block, err: Block) {
        super(ExprKind.TryIntrinsic, calleeKind, funcCallCtx)
        _operands.add(normal)
        _operands.add(err)
        addOperandUsers()
    }

    internal static func create(retTy: Type, calleeKind: IntrinsicKind, funcCallCtx: FuncCallContext, normal: Block, err: Block): TryIntrinsic {
        let expr = TryIntrinsic(calleeKind, funcCallCtx, normal, err)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `getArgs`.
     * @return The `Array<Value>` result.
     */
    public override func getArgs(): Array<Value> {
        assert(operands.size >= 2, "TryIntrinsic arguments are not set.")
        return operands[0..operands.size - 2].toArray()
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: TryIntrinsic): Bool {
        return refEq(this, other)
    }
}

sealed abstract class InvokeBase <: FuncCall & Equatable<InvokeBase> {
    internal var _overflowStrategy: OverflowStrategy = OverflowStrategy.NA

    /**
     * Gets the `callee` property.
     * @type { Function }
     */
    public prop callee: Function {
        get() {
            assert(!_operands.isEmpty(), "InvokeBase method is not set.")
            return (_operands[0] as Function).getOrThrow()
        }
    }

    /**
     * Gets the `methodGenericTypeParams` property.
     * @type { Array<GenericType> }
     */
    public prop methodGenericTypeParams: Array<GenericType> {
        get() {
            return callee.genericTypeParams
        }
    }

    /**
     * Gets the `methodName` property, including overflow strategy prefix when set.
     * @type { String }
     */
    public prop methodName: String {
        get() {
            let name = callee.srcCodeName
            if (_overflowStrategy != OverflowStrategy.NA) {
                return overflowStrategyPrefix(_overflowStrategy) + name
            }
            return name
        }
    }

    /**
     * Gets the `methodType` property.
     * @type { FuncType }
     */
    public prop methodType: FuncType {
        get() {
            return callee.funcType
        }
    }

    internal init(kind: ExprKind, callContext: InvokeCallContext) {
        super(kind, callContext.funcCallCtx)
        _overflowStrategy = callContext._overflowStrategy
        _operands.add(callContext.caller, at: 0)
        _operands.add(callContext.method, at: 0)
    }

    protected override func operandsToString(): String {
        let opStr = StringBuilder()
        if (let Some(ty) <- objType) {
            opStr.append(ty.toString() + "->")
        }
        opStr.append(callee.identifier)
        opStr.append(typeVecToString("<", instantiatedTypeArgs, ">"))
        let ops = _operands[1..]
        if (let temp <- valueIdVecToString("", ops, "", hasExceptionBranch()) && !temp.isEmpty()) {
            opStr.append(", " + temp)
        }
        return opStr.toString()
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: InvokeBase): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of Invoke.
 */
public class Invoke <: InvokeBase & Equatable<Invoke> {
    internal init(callContext: InvokeCallContext) {
        super(ExprKind.Invoke, callContext)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param retTy The `retTy` parameter.
     * @param callContext The `callContext` parameter.
     * @return The `Invoke` result.
     */
    public static func create(retTy: Type, callContext: InvokeCallContext): Invoke {
        let expr = Invoke(callContext)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `getArgs`.
     * @return The `Array<Value>` result.
     */
    public override func getArgs(): Array<Value> {
        assert(operands.size >= 2, "Invoke arguments are not set.")
        if (callee.isStatic()) {
            return operands[2..].toArray()
        } else {
            return operands[1..].toArray()
        }
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: Invoke): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of TryInvoke.
 */
public class TryInvoke <: InvokeBase & Equatable<TryInvoke> {
    /**
     * Gets the `errorBranch` property.
     * @type { Block }
     */
    public prop errorBranch: Block {
        get() {
            assert(operands.size >= 3, "TryInvoke error branch is not set.")
            if (let Some(b) <- (operands[operands.size - 1] as Block)) {
                return b
            }
            throw CHIRException("TryInvoke error branch operand '${operands[operands.size - 1].toString()}' is not a block.")
        }
    }

    /**
     * Gets the `normalBranch` property.
     * @type { Block }
     */
    public prop normalBranch: Block {
        get() {
            assert(operands.size >= 3, "TryInvoke normal branch is not set.")
            if (let Some(b) <- (operands[operands.size - 2] as Block)) {
                return b
            }
            throw CHIRException("TryInvoke normal branch operand '${operands[operands.size - 2].toString()}' is not a block.")
        }
    }

    internal init(callContext: InvokeCallContext, normal: Block, err: Block) {
        super(ExprKind.TryInvoke, callContext)
        _operands.add(normal)
        _operands.add(err)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param retTy The `retTy` parameter.
     * @param callContext The `callContext` parameter.
     * @param normal The `normal` parameter.
     * @param err The `err` parameter.
     * @return The `TryInvoke` result.
     */
    public static func create(retTy: Type, callContext: InvokeCallContext, normal: Block, err: Block): TryInvoke {
        let expr = TryInvoke(callContext, normal, err)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `getArgs`.
     * @return The `Array<Value>` result.
     */
    public override func getArgs(): Array<Value> {
        assert(operands.size >= 4, "TryInvoke arguments are not set.")
        if (callee.isStatic()) {
            return operands[2..operands.size - 2].toArray()
        } else {
            return operands[1..operands.size - 2].toArray()
        }
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: TryInvoke): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of GetElementByName.
 */
public class GetElementByName <: Expression & Equatable<GetElementByName> {
    internal let _fieldNames: ArrayList<String>

    /**
     * Gets the `fieldNames` property.
     * @type { Array<String> }
     */
    public prop fieldNames: Array<String> {
        get() {
            return _fieldNames.toArray()
        }
    }

    internal init(location: Value, fieldNames: ArrayList<String>) {
        super(ExprKind.GetElementByName, ArrayList<Value>([location]))
        this._fieldNames = fieldNames.clone()
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param location The `location` parameter.
     * @param fieldNames The `fieldNames` parameter.
     * @return The `GetElementByName` result.
     */
    public static func create(location: Value, fieldNames: ArrayList<String>): GetElementByName {
        let expr = GetElementByName(location, fieldNames)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let retTy = getFieldOfType(location.ty, fieldNames)
        let result = LocalVar(RefType.get(retTy), expr)
        expr._result = result
        return expr
    }

    protected override func operandsToString(): String {
        let fieldStr = "[" + String.join(_fieldNames.toArray(), delimiter: ", ") + "]"
        return baseOpsToString() + ", field: " + fieldStr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: GetElementByName): Bool {
        return refEq(this, other)
    }
}

public class GetElementRef <: Expression & Equatable<GetElementRef> {
    internal let _path: ArrayList<UInt64>

    public prop path: Array<UInt64> {
        get() {
            return _path.toArray()
        }
    }

    internal init(location: Value, path: ArrayList<UInt64>) {
        super(ExprKind.GetElementRef, ArrayList<Value>([location]))
        this._path = path.clone()
        addOperandUsers()
    }

    public static func create(location: Value, path: ArrayList<UInt64>): GetElementRef {
        let expr = GetElementRef(location, path)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let retTy = getFieldOfType(location.ty, path.mapTo({ i => Int64(i) }))
        let result = LocalVar(RefType.get(retTy), expr)
        expr._result = result
        return expr
    }

    protected override func operandsToString(): String {
        let strArray = ArrayList<String>(_path.size, { i => _path[i].toString() })
        let pathStr = "[" + String.join(strArray.toArray(), delimiter: ", ") + "]"
        return baseOpsToString() + ", path: " + pathStr
    }

    public operator func==(other: GetElementRef): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of GetException.
 */
public class GetException <: Expression & Equatable<GetException> {
    internal init() {
        super(ExprKind.GetException)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param retTy The `retTy` parameter.
     * @return The `GetException` result.
     */
    public static func create(retTy: Type): GetException {
        let expr = GetException()
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: GetException): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of GetInstantiateValue.
 */
public class GetInstantiateValue <: Expression & Equatable<GetInstantiateValue> {
    internal let _instantiateTypes: ArrayList<Type>

    /**
     * Gets the `instantiateTypes` property.
     * @type { Array<Type> }
     */
    public prop instantiateTypes: Array<Type> {
        get() {
            return _instantiateTypes.toArray()
        }
    }

    internal init(val: Function, instantiateTypes: ArrayList<Type>) {
        super(ExprKind.GetInstantiateValue, ArrayList<Value>([val]))
        this._instantiateTypes = instantiateTypes.clone()
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param val The `val` parameter.
     * @param instantiateTypes The `instantiateTypes` parameter.
     * @return The `GetInstantiateValue` result.
     */
    public static func create(val: Function, instantiateTypes: ArrayList<Type>): GetInstantiateValue {
        let expr = GetInstantiateValue(val, instantiateTypes)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(calculateFunctionInstType(val, instantiateTypes), expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: GetInstantiateValue): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of GetRTTI.
 */
public class GetRTTI <: Expression & Equatable<GetRTTI> {
    internal init(val: Value) {
        super(ExprKind.GetRtti, ArrayList<Value>([val]))
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param val The `val` parameter.
     * @return The `GetRTTI` result.
     */
    public static func create(val: Value): GetRTTI {
        let expr = GetRTTI(val)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(UnitType.get(), expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: GetRTTI): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of GetRTTIStatic.
 */
public class GetRTTIStatic <: Expression & Equatable<GetRTTIStatic> {
    internal let _ty: Type

    /**
     * Gets the `ty` property.
     * @type { Type }
     */
    public prop ty: Type {
        get() {
            return _ty
        }
    }

    internal init(ty: Type) {
        super(ExprKind.GetRttiStatic)
        this._ty = ty
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param ty The `ty` parameter.
     * @return The `GetRTTIStatic` result.
     */
    public static func create(ty: Type): GetRTTIStatic {
        let expr = GetRTTIStatic(ty)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(UnitType.get(), expr)
        expr._result = result
        return expr
    }

    protected override func operandsToString(): String {
        return ty.toString()
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: GetRTTIStatic): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of GoTo.
 */
public class GoTo <: Expression & Equatable<GoTo> {
    internal init(target: Block) {
        super(ExprKind.Goto)
        _operands.add(target)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param target The `target` parameter.
     * @return The `GoTo` result.
     */
    public static func create(target: Block): GoTo {
        let expr = GoTo(target)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: GoTo): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of InstanceOf.
 */
public class InstanceOf <: Expression & Equatable<InstanceOf> {
    private let _targetType: Type

    /**
     * Gets the `targetType` property.
     * @type { Type }
     */
    public prop targetType: Type {
        get() {
            return _targetType
        }
    }

    internal init(srcVal: Value, targetTy: Type) {
        super(ExprKind.InstanceOf, ArrayList<Value>([srcVal]))
        this._targetType = targetTy
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param srcVal The `srcVal` parameter.
     * @param targetTy The `targetTy` parameter.
     * @return The `InstanceOf` result.
     */
    public static func create(srcVal: Value, targetTy: Type): InstanceOf {
        let expr = InstanceOf(srcVal, targetTy)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(BoolType.get(), expr)
        expr._result = result
        return expr
    }

    protected override func operandsToString(): String {
        return baseOpsToString() + ", " + _targetType.toString()
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: InstanceOf): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of Lambda.
 */
public class Lambda <: Expression & Equatable<Lambda> {
    internal let _funcType: FuncType
    internal var _genericTypeParams = ArrayList<GenericType>()
    internal let _identifier: String
    internal var _genericDecl: ?Lambda = None
    internal var _isCompileTimeValue: Bool = false
    internal var _isLocalFunc: Bool = false
    internal var _paramDftValHostParam: ?Parameter = None
    internal var _parameters = ArrayList<Parameter>()
    internal var _returnValue: ?LocalVar = None
    internal let _srcCodeName: String

    /**
     * Gets the `body` property.
     * @type { BlockGroup }
     */
    public prop body: BlockGroup {
        get() {
            assert(!_blockGroups.isEmpty(), "Lambda body is not set.")
            return _blockGroups[0]
        }
    }

    /**
     * Gets the `funcType` property.
     * @type { FuncType }
     */
    public prop funcType: FuncType {
        get() {
            return _funcType
        }
    }

    /**
     * Gets the `genericTypeParams` property.
     * @type { Array<GenericType> }
     */
    public prop genericTypeParams: Array<GenericType> {
        get() {
            return _genericTypeParams.toArray()
        }
    }

    /**
     * Gets the `identifier` property.
     * @type { String }
     */
    public prop identifier: String {
        get() {
            return _identifier
        }
    }

    /**
     * Gets the `isCompileTimeValue` property.
     * @type { Bool }
     */
    public mut prop isCompileTimeValue: Bool {
        get() {
            return _isCompileTimeValue
        }
        set(v) {
            _isCompileTimeValue = v
        }
    }

    /**
     * Gets the `isLocalFunc` property.
     * @type { Bool }
     */
    public mut prop isLocalFunc: Bool {
        get() {
            return _isLocalFunc
        }
        set(v) {
            _isLocalFunc = v
        }
    }

    /**
     * Gets the `parameters` property.
     * @type { Array<Parameter> }
     */
    public prop parameters: Array<Parameter> {
        get() {
            return _parameters.toArray()
        }
    }

    /**
     * Gets the `returnValue` property.
     * @type { LocalVar }
     */
    public mut prop returnValue: LocalVar {
        get() {
            return _returnValue.getOrThrow()
        }
        set(v) {
            if (let Some(r) <- _returnValue) {
                r._isRetValue = false
            }
            _returnValue = v
            v._isRetValue = true
        }
    }

    /**
     * Gets the `srcCodeName` property.
     * @type { String }
     */
    public prop srcCodeName: String {
        get() {
            return _srcCodeName
        }
    }

    /**
     * Host parameter of the default-value desugar function, when present.
     * @type { ?Parameter }
     */
    public mut prop paramDftValHostParam: ?Parameter {
        get() {
            return _paramDftValHostParam
        }
        set(v) {
            _paramDftValHostParam = v
        }
    }

    /**
     * Generic Lambda of an instantiated nested local func, when present.
     * @type { ?Lambda }
     */
    public mut prop genericDecl: ?Lambda {
        get() {
            return _genericDecl
        }
        set(v) {
            _genericDecl = v
        }
    }

    internal init(ty: FuncType, identifier: String, srcName: String, genericTypeParams: ArrayList<GenericType>) {
        super(ExprKind.Lambda)
        this._identifier = identifier
        this._srcCodeName = srcName
        this._funcType = ty
        this._isLocalFunc = false
        this._genericTypeParams = genericTypeParams.clone()
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param ty The `ty` parameter.
     * @param identifier The `identifier` parameter.
     * @param srcName The `srcName` parameter.
     * @param genericTypeParams The `genericTypeParams` parameter.
     * @return The `Lambda` result.
     */
    public static func create(ty: FuncType, identifier: String, srcName: String, genericTypeParams: ArrayList<GenericType>): Lambda {
        let expr = Lambda(ty, identifier, srcName, genericTypeParams)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(ty, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `initBody`.
     * @return The `Unit` result.
     */
    public func initBody(): Unit {
        let bodyId = topLevelFunc.generateBlockGroupId().toString()
        let body = BlockGroup(bodyId, this)
        body._attributes.setAttr(Attribute.PluginAdded, true)
        addBlockGroup(body)
        let bb = body.appendBlock()
        body.setEntryBlock(bb)
    }

    /**
     * Performs the public behavior of `initParameters`.
     * @return The `Unit` result.
     */
    public func initParameters(): Unit {
        for (paramTy in _funcType.paramTypes) {
            appendParameter(paramTy)
        }
    }

    /**
     * Performs the public behavior of `toString`.
     * @return The `String` result.
     */
    public func toString(): String {
        return lambdaToString(this, 0)
    }

    protected override func getExtraCommentString(): String {
        var comments = ArrayList<String>()
        if (!_srcCodeName.isEmpty()) {
            comments.add("srcCodeName: " + _srcCodeName)
        }
        if (let Some(host) <- _paramDftValHostParam) {
            comments.add(paramDftValHostParamComment(host))
        }
        if (let Some(gDecl) <- _genericDecl) {
            comments.add("genericDecl: " + gDecl.identifier)
        }
        if (comments.isEmpty()) {
            return ""
        }
        return String.join(comments.toArray(), delimiter: ", ")
    }

    internal func appendParameter(ty: Type): Parameter {
        let identifier = LOCAL_VAR_PREFIX + topLevelFunc.generateLocalId().toString()
        let result = Parameter(ty, identifier, this)
        result._attributes.setAttr(Attribute.PluginAdded, true)
        _parameters.add(result)
        return result
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: Lambda): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of Load.
 */
public class Load <: Expression & Equatable<Load> {
    /**
     * Gets the `srcAddress` property.
     * @type { Value }
     */
    public prop srcAddress: Value {
        get() {
            assert(operands.size == 1, "Load operand is not set.")
            return operands[0]
        }
    }

    internal init(location: Value) {
        super(ExprKind.Load, ArrayList<Value>([location]))
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param location The `location` parameter.
     * @return The `Load` result.
     */
    public static func create(location: Value): Load {
        let expr = Load(location)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(location._type._typeArgs[0], expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: Load): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of MultiBranch.
 */
public class MultiBranch <: Expression & Equatable<MultiBranch> {
    internal let _caseValues: ArrayList<UInt64>
    // Kept internal because this metadata is consumed only by compiler unreachable diagnostics after plugin return.
    internal var _sourceExpr: SourceExpr = SourceExpr.Other

    /**
     * Gets the `caseValues` property.
     * @type { Array<UInt64> }
     */
    public prop caseValues: Array<UInt64> {
        get() {
            return _caseValues.toArray()
        }
    }

    /**
     * Gets the `condition` property.
     * @type { Value }
     */
    public prop condition: Value {
        get() {
            assert(!operands.isEmpty(), "MultiBranch condition is not set.")
            return operands[0]
        }
    }

    /**
     * Gets the `defaultTarget` property.
     * @type { Block }
     */
    public prop defaultTarget: Block {
        get() {
            assert(operands.size >= 2, "MultiBranch default target is not set.")
            if (let Some(b) <- (operands[1] as Block)) {
                return b
            }
            throw CHIRException("MultiBranch default target operand at index 1 is not a block.")
        }
    }

    /**
     * Gets the `targetsWithoutDefault` property.
     * @type { Array<Block> }
     */
    public prop targetsWithoutDefault: Array<Block> {
        get() {
            assert(operands.size >= 3, "MultiBranch normal targets are not set.")
            return operands[2..].mapTo({ i =>
                if (let Some(b) <- (i as Block)) {
                    return b
                }
                throw CHIRException("MultiBranch target operand '${i.toString()}' is not a block.")
            }).toArray()
        }
    }

    internal init(condition: Value, default: Block, targets: ArrayList<Block>, caseValues: ArrayList<UInt64>) {
        super(ExprKind.MultiBranch, ArrayList<Value>([condition]))
        _operands.add(default)
        _operands.add(all: ArrayList<Value>(targets.size, { i => targets[i] }))
        _caseValues = caseValues
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param condition The `condition` parameter.
     * @param default The `default` parameter.
     * @param targets The `targets` parameter.
     * @param caseValues The `caseValues` parameter.
     * @return The `MultiBranch` result.
     */
    public static func create(condition: Value, default: Block, targets: ArrayList<Block>, caseValues: ArrayList<UInt64>): MultiBranch {
        let expr = MultiBranch(condition, default, targets, caseValues)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        return expr
    }

    protected override func operandsToString(): String {
        var res = ArrayList<String>()
        res.add(condition.identifier)
        res.add(defaultTarget.identifier)
        for (i in 0..targetsWithoutDefault.size) {
            res.add("[" + caseValues[i].toString() + ", " + targetsWithoutDefault[i].identifier + "]")
        }
        return String.join(res.toArray(), delimiter: ", ")
    }

    // Keep MultiBranch source metadata visible in plugin-side CHIR dumps, matching Branch diagnostics.
    protected override func getExtraCommentString(): String {
        return "sourceExpr: " + _sourceExpr.toString()
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: MultiBranch): Bool {
        return refEq(this, other)
    }
}

sealed abstract class NumericCastBase <: TypeCast & Equatable<NumericCastBase> {
    internal var _overflow: OverflowStrategy

    /**
     * Gets the `overflow` property.
     * @type { OverflowStrategy }
     */
    public mut prop overflow: OverflowStrategy {
        get() {
            return _overflow
        }
        set(v) {
            _overflow = v
        }
    }

    internal init(kind: ExprKind, srcVal: Value, overflow: OverflowStrategy) {
        super(kind, srcVal)
        this._overflow = overflow
    }

    protected override func getExtraCommentString(): String {
        if (overflow != OverflowStrategy.NA) {
            return "Overflow: " + overflow.toString()
        }
        return ""
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: NumericCastBase): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of NumericCast.
 */
public class NumericCast <: NumericCastBase & Equatable<NumericCast> {
    internal init(srcVal: Value, overflow: OverflowStrategy) {
        super(ExprKind.NumericCast, srcVal, overflow)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param srcVal The `srcVal` parameter.
     * @param targetType The `targetType` parameter.
     * @param overflow The `overflow` parameter.
     * @return The `NumericCast` result.
     */
    public static func create(srcVal: Value, targetType: Type, overflow: OverflowStrategy): NumericCast {
        let expr = NumericCast(srcVal, overflow)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(targetType, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: NumericCast): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of TryNumericCast.
 */
public class TryNumericCast <: NumericCastBase & Equatable<TryNumericCast> {
    /**
     * Gets the `errorBranch` property.
     * @type { Block }
     */
    public prop errorBranch: Block {
        get() {
            assert(operands.size >= 2, "TryNumericCast error branch is not set.")
            if (let Some(b) <- (operands[operands.size - 1] as Block)) {
                return b
            }
            throw CHIRException("TryNumericCast error branch operand '${operands[operands.size - 1].toString()}' is not a block.")
        }
    }

    /**
     * Gets the `normalBranch` property.
     * @type { Block }
     */
    public prop normalBranch: Block {
        get() {
            assert(operands.size >= 2, "TryNumericCast normal branch is not set.")
            if (let Some(b) <- (operands[operands.size - 2] as Block)) {
                return b
            }
            throw CHIRException("TryNumericCast normal branch operand '${operands[operands.size - 2].toString()}' is not a block.")
        }
    }

    internal init(srcVal: Value, normal: Block, err: Block) {
        super(ExprKind.TryNumericCast, srcVal, OverflowStrategy.Throwing)
        _operands.add(normal)
        _operands.add(err)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param srcVal The `srcVal` parameter.
     * @param targetType The `targetType` parameter.
     * @param normal The `normal` parameter.
     * @param err The `err` parameter.
     * @return The `TryNumericCast` result.
     */
    public static func create(srcVal: Value, targetType: Type, normal: Block, err: Block): TryNumericCast {
        let expr = TryNumericCast(srcVal, normal, err)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(targetType, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: TryNumericCast): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of RaiseException.
 */
public class RaiseException <: Expression & Equatable<RaiseException> {
    internal init(value: Value) {
        super(ExprKind.RaiseException, ArrayList<Value>([value]))
        addOperandUsers()
    }

    internal init(value: Value, successor: Block) {
        super(ExprKind.RaiseException, ArrayList<Value>([value]))
        _operands.add(successor)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param value The `value` parameter.
     * @param successor The `successor` parameter.
     * @return The `RaiseException` result.
     */
    public static func create(value: Value, successor: Block): RaiseException {
        let expr = RaiseException(value, successor)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        return expr
    }

    /**
     * Performs the public behavior of `create`.
     * @param value The `value` parameter.
     * @return The `RaiseException` result.
     */
    public static func create(value: Value): RaiseException {
        let expr = RaiseException(value)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: RaiseException): Bool {
        return refEq(this, other)
    }
}

sealed abstract class RawArrayAllocateBase <: Expression & Equatable<RawArrayAllocateBase> {
    private let _elementType: Type

    /**
     * Gets the `elementType` property.
     * @type { Type }
     */
    public prop elementType: Type {
        get() {
            return _elementType
        }
    }

    internal init(kind: ExprKind, elementType: Type, size: Value) {
        super(kind, ArrayList<Value>([size]))
        this._elementType = elementType
    }

    protected override func operandsToString(): String {
        return _elementType.toString() + ", " + baseOpsToString()
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: RawArrayAllocateBase): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of RawArrayAllocate.
 */
public class RawArrayAllocate <: RawArrayAllocateBase & Equatable<RawArrayAllocate> {
    internal init(elementType: Type, size: Value) {
        super(ExprKind.RawArrayAllocate, elementType, size)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param elementType The `elementType` parameter.
     * @param size The `size` parameter.
     * @return The `RawArrayAllocate` result.
     */
    public static func create(elementType: Type, size: Value): RawArrayAllocate {
        let expr = RawArrayAllocate(elementType, size)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(RefType.get(RawArrayType.get(elementType, 1)), expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: RawArrayAllocate): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of TryRawArrayAllocate.
 */
public class TryRawArrayAllocate <: RawArrayAllocateBase & Equatable<TryRawArrayAllocate> {
    /**
     * Gets the `errorBranch` property.
     * @type { Block }
     */
    public prop errorBranch: Block {
        get() {
            assert(operands.size >= 2, "TryRawArrayAllocate error branch is not set.")
            if (let Some(b) <- (operands[operands.size - 1] as Block)) {
                return b
            }
            throw CHIRException("TryRawArrayAllocate error branch operand '${operands[operands.size - 1].toString()}' is not a block.")
        }
    }

    /**
     * Gets the `normalBranch` property.
     * @type { Block }
     */
    public prop normalBranch: Block {
        get() {
            assert(operands.size >= 2, "TryRawArrayAllocate normal branch is not set.")
            if (let Some(b) <- (operands[operands.size - 2] as Block)) {
                return b
            }
            throw CHIRException("TryRawArrayAllocate normal branch operand '${operands[operands.size - 2].toString()}' is not a block.")
        }
    }

    internal init(elementType: Type, size: Value, normal: Block, err: Block) {
        super(ExprKind.TryRawArrayAllocate, elementType, size)
        _operands.add(normal)
        _operands.add(err)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param elementType The `elementType` parameter.
     * @param size The `size` parameter.
     * @param normal The `normal` parameter.
     * @param err The `err` parameter.
     * @return The `TryRawArrayAllocate` result.
     */
    public static func create(elementType: Type, size: Value, normal: Block, err: Block): TryRawArrayAllocate {
        let expr = TryRawArrayAllocate(elementType, size, normal, err)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(RefType.get(RawArrayType.get(elementType, 1)), expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: TryRawArrayAllocate): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of RawArrayInitByValue.
 */
public class RawArrayInitByValue <: Expression & Equatable<RawArrayInitByValue> {
    internal init(memory: Value, size: Value, initVal: Value) {
        super(ExprKind.RawArrayInitByValue, ArrayList<Value>([memory, size, initVal]))
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param memory The `memory` parameter.
     * @param size The `size` parameter.
     * @param initVal The `initVal` parameter.
     * @return The `RawArrayInitByValue` result.
     */
    public static func create(memory: Value, size: Value, initVal: Value): RawArrayInitByValue {
        let expr = RawArrayInitByValue(memory, size, initVal)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(UnitType.get(), expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: RawArrayInitByValue): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of RawArrayLiteralInit.
 */
public class RawArrayLiteralInit <: Expression & Equatable<RawArrayLiteralInit> {
    internal init(memory: Value, elements: ArrayList<Value>) {
        super(ExprKind.RawArrayLiteralInit, elements)
        _operands.add(memory, at: 0)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param memory The `memory` parameter.
     * @param elements The `elements` parameter.
     * @return The `RawArrayLiteralInit` result.
     */
    public static func create(memory: Value, elements: ArrayList<Value>): RawArrayLiteralInit {
        let expr = RawArrayLiteralInit(memory, elements)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(UnitType.get(), expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: RawArrayLiteralInit): Bool {
        return refEq(this, other)
    }
}

sealed abstract class SpawnBase <: Expression & Equatable<SpawnBase> {
    internal var _executeClosure: ?Function = None

    // serializer may query executeClosure; keep it settable
    /**
     * Gets the `executeClosure` property.
     * @type { Function }
     */
    public mut prop executeClosure: Function {
        get() {
            return _executeClosure.getOrThrow()
        }
        set(v) {
            _executeClosure = v
        }
    }

    internal init(kind: ExprKind, operands: ArrayList<Value>) {
        super(kind, operands)
    }

    /**
     * Performs the public behavior of `needExecuteClosure`.
     * @return The `Bool` result.
     */
    public func needExecuteClosure(): Bool {
        return _executeClosure.isSome()
    }

    protected override func getExtraCommentString(): String {
        if (needExecuteClosure()) {
            return "executeClosure: " + executeClosure.identifier
        }
        return ""
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: SpawnBase): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of Spawn.
 */
public class Spawn <: SpawnBase & Equatable<Spawn> {
    internal init(lambda: Value) {
        super(ExprKind.Spawn, ArrayList<Value>([lambda]))
        addOperandUsers()
    }

    internal init(lambda: Value, arg: Value) {
        super(ExprKind.Spawn, ArrayList<Value>([lambda, arg]))
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param retTy The `retTy` parameter.
     * @param lambda The `lambda` parameter.
     * @return The `Spawn` result.
     */
    public static func create(retTy: Type, lambda: Value): Spawn {
        let expr = Spawn(lambda)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `create`.
     * @param retTy The `retTy` parameter.
     * @param lambda The `lambda` parameter.
     * @param arg The `arg` parameter.
     * @return The `Spawn` result.
     */
    public static func create(retTy: Type, lambda: Value, arg: Value): Spawn {
        let expr = Spawn(lambda, arg)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: Spawn): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of TrySpawn.
 */
public class TrySpawn <: SpawnBase & Equatable<TrySpawn> {
    /**
     * Gets the `errorBranch` property.
     * @type { Block }
     */
    public prop errorBranch: Block {
        get() {
            return (operands[operands.size - 1] as Block).getOrThrow()
        }
    }

    /**
     * Gets the `normalBranch` property.
     * @type { Block }
     */
    public prop normalBranch: Block {
        get() {
            return (operands[operands.size - 2] as Block).getOrThrow()
        }
    }

    internal init(lambda: Value, arg: Value, normal: Block, err: Block) {
        super(ExprKind.TrySpawn, ArrayList<Value>([lambda, arg]))
        _operands.add(normal)
        _operands.add(err)
        addOperandUsers()
    }

    internal init(lambda: Value, normal: Block, err: Block) {
        super(ExprKind.TrySpawn, ArrayList<Value>([lambda]))
        _operands.add(normal)
        _operands.add(err)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param retTy The `retTy` parameter.
     * @param lambda The `lambda` parameter.
     * @param normal The `normal` parameter.
     * @param err The `err` parameter.
     * @return The `TrySpawn` result.
     */
    public static func create(retTy: Type, lambda: Value, normal: Block, err: Block): TrySpawn {
        let expr = TrySpawn(lambda, normal, err)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `create`.
     * @param retTy The `retTy` parameter.
     * @param lambda The `lambda` parameter.
     * @param arg The `arg` parameter.
     * @param normal The `normal` parameter.
     * @param err The `err` parameter.
     * @return The `TrySpawn` result.
     */
    public static func create(retTy: Type, lambda: Value, arg: Value, normal: Block, err: Block): TrySpawn {
        let expr = TrySpawn(lambda, arg, normal, err)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: TrySpawn): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of Store.
 */
public class Store <: Expression & Equatable<Store> {
    /**
     * Gets the `dstAddress` property.
     * @type { Value }
     */
    public prop dstAddress: Value {
        get() {
            assert(operands.size == 2, "Store operand is not set.")
            return operands[1]
        }
    }

    /**
     * Gets the `srcValue` property.
     * @type { Value }
     */
    public prop srcValue: Value {
        get() {
            assert(operands.size == 2, "Store operand is not set.")
            return operands[0]
        }
    }

    internal init(val: Value, location: Value) {
        super(ExprKind.Store, ArrayList<Value>([val, location]))
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param val The `val` parameter.
     * @param location The `location` parameter.
     * @return The `Store` result.
     */
    public static func create(val: Value, location: Value): Store {
        let expr = Store(val, location)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(UnitType.get(), expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: Store): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of StoreElementByName.
 */
public class StoreElementByName <: Expression & Equatable<StoreElementByName> {
    internal let _fieldNames: ArrayList<String>

    /**
     * Gets the `fieldNames` property.
     * @type { Array<String> }
     */
    public prop fieldNames: Array<String> {
        get() {
            return _fieldNames.toArray()
        }
    }

    /**
     * Gets the `srcValue` property.
     * @type { Value }
     */
    public prop srcValue: Value {
        get() {
            assert(operands.size == 2, "StoreElementByName operand is not set.")
            return operands[0]
        }
    }

    internal init(val: Value, location: Value, fieldNames: ArrayList<String>) {
        super(ExprKind.StoreElementByName, ArrayList<Value>([val, location]))
        this._fieldNames = fieldNames.clone()
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param val The `val` parameter.
     * @param location The `location` parameter.
     * @param fieldNames The `fieldNames` parameter.
     * @return The `StoreElementByName` result.
     */
    public static func create(val: Value, location: Value, fieldNames: ArrayList<String>): StoreElementByName {
        let expr = StoreElementByName(val, location, fieldNames)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(UnitType.get(), expr)
        expr._result = result
        return expr
    }

    protected override func operandsToString(): String {
        let fieldStr = "[" + String.join(_fieldNames.toArray(), delimiter: ", ") + "]"
        return baseOpsToString() + ", field: " + fieldStr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: StoreElementByName): Bool {
        return refEq(this, other)
    }
}

public class StoreElementRef <: Expression & Equatable<StoreElementRef> {
    internal let _path: ArrayList<UInt64>

    public prop path: Array<UInt64> {
        get() {
            return _path.toArray()
        }
    }

    /**
     * Gets the `srcValue` property.
     * @type { Value }
     */
    public prop srcValue: Value {
        get() {
            assert(operands.size == 2, "StoreElementRef operand is not set.")
            return operands[0]
        }
    }

    internal init(val: Value, location: Value, path: ArrayList<UInt64>) {
        super(ExprKind.StoreElementRef, ArrayList<Value>([val, location]))
        this._path = path.clone()
        addOperandUsers()
    }

    public static func create(val: Value, location: Value, path: ArrayList<UInt64>): StoreElementRef {
        let expr = StoreElementRef(val, location, path)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(UnitType.get(), expr)
        expr._result = result
        return expr
    }

    protected override func operandsToString(): String {
        let strArray = ArrayList<String>(_path.size, { i => _path[i].toString() })
        let pathStr = "[" + String.join(strArray.toArray(), delimiter: ", ") + "]"
        return baseOpsToString() + ", path: " + pathStr
    }

    public operator func==(other: StoreElementRef): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of Tuple.
 */
public class Tuple <: Expression & Equatable<Tuple> {
    /**
     * Gets the `elements` property.
     * @type { Array<Value> }
     */
    public prop elements: Array<Value> {
        get() {
            return operands.toArray()
        }
    }

    internal init(elements: ArrayList<Value>) {
        super(ExprKind.Tuple, elements)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param elements The `elements` parameter.
     * @return The `Tuple` result.
     */
    public static func create(elements: ArrayList<Value>): Tuple {
        assert(!elements.isEmpty(), "Tuple elements are not set.")
        let expr = Tuple(elements)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(TupleType.get(elements.mapTo<Type>({ e => e.ty }).toArray()), expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: Tuple): Bool {
        return refEq(this, other)
    }
}

sealed abstract class TypeCast <: Expression & Equatable<TypeCast> {
    /**
     * Gets the `sourceType` property.
     * @type { Type }
     */
    public prop sourceType: Type {
        get() {
            assert(!operands.isEmpty(), "TypeCast source value is not set.")
            return operands[0].ty
        }
    }

    /**
     * Gets the `srcValue` property.
     * @type { Value }
     */
    public prop srcValue: Value {
        get() {
            assert(!operands.isEmpty(), "TypeCast source value is not set.")
            return operands[0]
        }
    }

    /**
     * Gets the `targetType` property.
     * @type { Type }
     */
    public prop targetType: Type {
        get() {
            return _result.getOrThrow().ty
        }
    }

    internal init(kind: ExprKind, srcVal: Value) {
        super(kind, ArrayList<Value>([srcVal]))
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: TypeCast): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of Box.
 */
public class Box <: TypeCast & Equatable<Box> {
    internal init(srcVal: Value) {
        super(ExprKind.Box, srcVal)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param srcVal The `srcVal` parameter.
     * @param targetType The `targetType` parameter.
     * @return The `Box` result.
     */
    public static func create(srcVal: Value, targetType: Type): Box {
        let expr = Box(srcVal)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(targetType, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: Box): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of StaticCast.
 */
public class StaticCast <: TypeCast & Equatable<StaticCast> {
    internal init(srcVal: Value) {
        super(ExprKind.StaticCast, srcVal)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param srcVal The `srcVal` parameter.
     * @param targetType The `targetType` parameter.
     * @return The `StaticCast` result.
     */
    public static func create(srcVal: Value, targetType: Type): StaticCast {
        let expr = StaticCast(srcVal)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(targetType, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: StaticCast): Bool {
        return refEq(this, other)
    }
}

public class CastToConcrete <: TypeCast & Equatable<CastToConcrete> {
    internal init(srcVal: Value) {
        super(ExprKind.CastToConcrete, srcVal)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param srcVal The `srcVal` parameter.
     * @param targetType The `targetType` parameter.
     * @return The `CastToConcrete` result.
     */
    public static func create(srcVal: Value, targetType: Type): CastToConcrete {
        let expr = CastToConcrete(srcVal)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(targetType, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: CastToConcrete): Bool {
        return refEq(this, other)
    }
}

public class CastToGeneric <: TypeCast & Equatable<CastToGeneric> {
    internal init(srcVal: Value) {
        super(ExprKind.CastToGeneric, srcVal)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param srcVal The `srcVal` parameter.
     * @param targetType The `targetType` parameter.
     * @return The `CastToGeneric` result.
     */
    public static func create(srcVal: Value, targetType: Type): CastToGeneric {
        let expr = CastToGeneric(srcVal)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(targetType, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: CastToGeneric): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of UnboxToRef.
 */
public class UnboxToRef <: TypeCast & Equatable<UnboxToRef> {
    internal init(srcVal: Value) {
        super(ExprKind.UnboxToRef, srcVal)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param srcVal The `srcVal` parameter.
     * @param targetType The `targetType` parameter.
     * @return The `UnboxToRef` result.
     */
    public static func create(srcVal: Value, targetType: Type): UnboxToRef {
        let expr = UnboxToRef(srcVal)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(targetType, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: UnboxToRef): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of UnboxToValue.
 */
public class UnboxToValue <: TypeCast & Equatable<UnboxToValue> {
    internal init(srcVal: Value) {
        super(ExprKind.UnboxToValue, srcVal)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param srcVal The `srcVal` parameter.
     * @param targetType The `targetType` parameter.
     * @return The `UnboxToValue` result.
     */
    public static func create(srcVal: Value, targetType: Type): UnboxToValue {
        let expr = UnboxToValue(srcVal)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(targetType, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: UnboxToValue): Bool {
        return refEq(this, other)
    }
}

sealed abstract class UnaryExpressionBase <: Expression & Equatable<UnaryExpressionBase> {
    internal var _overflow: OverflowStrategy

    /**
     * Gets the `overflow` property.
     * @type { OverflowStrategy }
     */
    public mut prop overflow: OverflowStrategy {
        get() {
            return _overflow
        }
        set(v) {
            _overflow = v
        }
    }

    internal init(kind: ExprKind, op: Value) {
        super(kind, ArrayList<Value>([op]))
        this._overflow = OverflowStrategy.NA
    }

    protected override func getExtraCommentString(): String {
        if (_overflow != OverflowStrategy.NA) {
            return "Overflow: " + _overflow.toString()
        }
        return ""
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: UnaryExpressionBase): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of TryUnaryExpression.
 */
public class TryUnaryExpression <: UnaryExpressionBase & Equatable<TryUnaryExpression> {
    /**
     * Gets the `errorBranch` property.
     * @type { Block }
     */
    public prop errorBranch: Block {
        get() {
            assert(operands.size == 3, "TryUnaryExpression error branch is not set.")
            if (let Some(b) <- (operands[operands.size - 1] as Block)) {
                return b
            }
            throw CHIRException("TryUnaryExpression error branch operand '${operands[operands.size - 1].toString()}' is not a block.")
        }
    }

    /**
     * Gets the `normalBranch` property.
     * @type { Block }
     */
    public prop normalBranch: Block {
        get() {
            assert(operands.size == 3, "TryUnaryExpression normal branch is not set.")
            if (let Some(b) <- (operands[operands.size - 2] as Block)) {
                return b
            }
            throw CHIRException("TryUnaryExpression normal branch operand '${operands[operands.size - 2].toString()}' is not a block.")
        }
    }

    internal init(kind: ExprKind, op: Value, normal: Block, err: Block) {
        super(kind, op)
        _operands.add(normal)
        _operands.add(err)
        this._overflow = OverflowStrategy.Throwing
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param op The `op` parameter.
     * @param normal The `normal` parameter.
     * @param err The `err` parameter.
     * @return The `TryUnaryExpression` result.
     */
    public static func create(op: Value, normal: Block, err: Block): TryUnaryExpression {
        let expr = TryUnaryExpression(TryNeg, op, normal, err)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(op.ty, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: TryUnaryExpression): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of UnaryExpression.
 */
public class UnaryExpression <: UnaryExpressionBase & Equatable<UnaryExpression> {
    internal init(kind: ExprKind, op: Value) {
        super(kind, op)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param kind The `kind` parameter.
     * @param op The `op` parameter.
     * @return The `UnaryExpression` result.
     */
    public static func create(kind: UnaryExprKind, op: Value): UnaryExpression {
        let exprKind = kind.toExprKind(false)
        if (!exprKind.isUnary() || exprKind.isTerminator()) {
            throw CHIRException("UnaryExpression.create: Invalid kind '${kind.toString()}'.")
        }
        let expr = UnaryExpression(exprKind, op)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let retType = if (exprKind == ExprKind.Not) {
            BoolType.get()
        } else {
            op.ty
        }
        let result = LocalVar(retType, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: UnaryExpression): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of VArrayBuilder.
 */
public class VArrayBuilder <: Expression & Equatable<VArrayBuilder> {
    internal static let SIZE_INDEX: Int64 = 0
    internal static let INIT_VAL_INDEX: Int64 = 1
    internal static let INIT_FUNC_INDEX: Int64 = 2
    internal static let NORMAL_OPERAND_COUNT: Int64 = 3

    /** Number of elements in the VArray. */
    public prop size: Value {
        get() { _operands[SIZE_INDEX] }
    }

    /** Repeated element value, or Constant(null) when using an initializer function. */
    public prop initVal: Value {
        get() { _operands[INIT_VAL_INDEX] }
    }

    /** Initializer function, or Constant(null) when repeating an element value. */
    public prop initFunc: Value {
        get() { _operands[INIT_FUNC_INDEX] }
    }

    internal init(size: Value, initVal: Value, initFunc: Value) {
        super(ExprKind.VArrayBuilder, ArrayList<Value>([size, initVal, initFunc]))
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param retTy The `retTy` parameter.
     * @param size The `size` parameter.
     * @param initVal The `initVal` parameter.
     * @param initFunc The `initFunc` parameter.
     * @return The `VArrayBuilder` result.
     */
    public static func create(retTy: Type, size: Value, initVal: Value, initFunc: Value): VArrayBuilder {
        let expr = VArrayBuilder(size, initVal, initFunc)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: VArrayBuilder): Bool {
        return refEq(this, other)
    }
}

/**
 * VArray construction that transfers control to normalBranch or errorBranch.
 */
public class TryVArrayBuilder <: Expression & Equatable<TryVArrayBuilder> {
    // Serialized successor indices follow the three fixed normal operand slots.
    internal static let NORMAL_BRANCH_INDEX: Int64 = VArrayBuilder.NORMAL_OPERAND_COUNT
    internal static let ERROR_BRANCH_INDEX: Int64 = NORMAL_BRANCH_INDEX + 1

    /** Number of elements in the VArray. */
    public prop size: Value {
        get() { _operands[VArrayBuilder.SIZE_INDEX] }
    }

    /** Repeated element value, or Constant(null) when using an initializer function. */
    public prop initVal: Value {
        get() { _operands[VArrayBuilder.INIT_VAL_INDEX] }
    }

    /** Initializer function, or Constant(null) when repeating an element value. */
    public prop initFunc: Value {
        get() { _operands[VArrayBuilder.INIT_FUNC_INDEX] }
    }

    /** Target reached when construction completes successfully. */
    public prop normalBranch: Block {
        get() {
            if (let Some(block) <- (_operands[NORMAL_BRANCH_INDEX] as Block)) {
                return block
            }
            throw CHIRException("TryVArrayBuilder normal branch operand '${_operands[NORMAL_BRANCH_INDEX].toString()}' is not a block.")
        }
    }

    /** Target reached when the initializer throws an exception. */
    public prop errorBranch: Block {
        get() {
            if (let Some(block) <- (_operands[ERROR_BRANCH_INDEX] as Block)) {
                return block
            }
            throw CHIRException("TryVArrayBuilder error branch operand '${_operands[ERROR_BRANCH_INDEX].toString()}' is not a block.")
        }
    }

    internal init(size: Value, initVal: Value, initFunc: Value, normal: Block, err: Block) {
        super(ExprKind.TryVArrayBuilder, ArrayList<Value>([size, initVal, initFunc, normal, err]))
        addOperandUsers()
    }

    /**
     * Creates a VArray constructor with explicit exception control flow.
     * @param retTy Result VArray type.
     * @param size Element count.
     * @param initVal Repeated value, or Constant(null) for function initialization.
     * @param initFunc Initializer function, or Constant(null) for repeated-value initialization.
     * @param normal Success target.
     * @param err Exception target.
     * @return The detached TryVArrayBuilder terminator.
     */
    public static func create(
        retTy: Type, size: Value, initVal: Value, initFunc: Value, normal: Block, err: Block
    ): TryVArrayBuilder {
        let expr = TryVArrayBuilder(size, initVal, initFunc, normal, err)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        expr._result = LocalVar(retTy, expr)
        return expr
    }

    public operator func==(other: TryVArrayBuilder): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of VArrayExpr.
 */
public class VArrayExpr <: Expression & Equatable<VArrayExpr> {
    internal init(elements: ArrayList<Value>) {
        super(ExprKind.VArrayExpr, elements)
        addOperandUsers()
    }

    /**
     * Performs the public behavior of `create`.
     * @param elements The `elements` parameter.
     * @return The `VArrayExpr` result.
     */
    public static func create(elements: ArrayList<Value>): VArrayExpr {
        assert(!elements.isEmpty(), "VArrayExpr elements are not set.")
        let expr = VArrayExpr(elements)
        expr._attributes.setAttr(Attribute.PluginAdded, true)
        let retTy = VArrayType.get(elements[0].ty, elements.size)
        let result = LocalVar(retTy, expr)
        expr._result = result
        return expr
    }

    /**
     * Performs the public behavior of `func`.
     * @param other The `other` parameter.
     * @return The `Bool` result.
     */
    public operator func==(other: VArrayExpr): Bool {
        return refEq(this, other)
    }
}

/**
 * Public definition of FuncCallContext.
 */
public class FuncCallContext {
    internal let _args: ArrayList<Value>
    internal let _instTypeArgs: ArrayList<Type>
    internal let _objType: ?Type

    /**
     * Gets the `args` property.
     * @type { Array<Value> }
     */
    public prop args: Array<Value> {
        get() {
            return _args.toArray()
        }
    }

    /**
     * Gets the `instTypeArgs` property.
     * @type { Array<Type> }
     */
    public prop instTypeArgs: Array<Type> {
        get() {
            return _instTypeArgs.toArray()
        }
    }

    /**
     * Gets the `objType` property.
     * @type { ?Type }
     */
    public prop objType: ?Type {
        get() {
            return _objType
        }
    }

    /**
     * Performs the public behavior of `func`.
     * @param args The `args` parameter.
     * @param instTypeArgs The `instTypeArgs` parameter.
     * @param objType The `objType` parameter.
     */
    public init(args: Array<Value>, instTypeArgs: Array<Type>, objType: ?Type) {
        this._args = ArrayList<Value>.of(args)
        this._instTypeArgs = ArrayList<Type>.of(instTypeArgs)
        this._objType = objType
    }

    public func setArg(index: Int64, arg: Value): Unit {
        _args[index] = arg
    }

    public func setInstTypeArg(index: Int64, arg: Type): Unit {
        _instTypeArgs[index] = arg
    }
}

/**
 * Public definition of InvokeCallContext.
 */
public class InvokeCallContext {
    internal let _caller: Value
    internal let _funcCallCtx: FuncCallContext
    internal let _method: Function
    internal let _overflowStrategy: OverflowStrategy

    /**
     * Gets the `caller` property.
     * @type { Value }
     */
    public prop caller: Value {
        get() {
            return _caller
        }
    }

    /**
     * Gets the `funcCallCtx` property.
     * @type { FuncCallContext }
     */
    public prop funcCallCtx: FuncCallContext {
        get() {
            return _funcCallCtx
        }
    }

    /**
     * Gets the `method` property.
     * @type { Function }
     */
    public prop method: Function {
        get() {
            return _method
        }
    }

    /**
     * Performs the public behavior of `func`.
     * @param caller The object in Invoke, or the rtti in InvokeStatic.
     * @param funcCallCtx The `funcCallCtx` parameter.
     * @param method The virtual method, like callee in Apply.
     * @param overflowStrategy Overflow strategy for interface overflow operator calls.
     */
    public init(caller: Value, funcCallCtx: FuncCallContext, method: Function,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA) {
        this._caller = caller
        this._funcCallCtx = funcCallCtx
        this._method = method
        this._overflowStrategy = overflowStrategy
    }
}
