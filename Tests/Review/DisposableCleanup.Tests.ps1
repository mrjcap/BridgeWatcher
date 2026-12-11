$script:ModulePath = Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath "../../BridgeWatcher")
$script:Files = Get-ChildItem -Path $script:ModulePath -Recurse -Include *.ps1 | Where-Object -FilterScript {
    $_.FullName -match '[\\/](Public|Private)[\\/]'
}
$Psm1Path = Resolve-Path -Path (Join-Path -Path $script:ModulePath -ChildPath "BridgeWatcher.psm1")

<#
.SYNOPSIS
    Finds assignment variable for node.

.DESCRIPTION
Inspects the assignment target and returns its variable name when the target is a variable.

.PARAMETER node
The AST node to inspect or use as the starting point of the search.
#>
function global:Find-AssignmentVariable($node) {
    $parent = $node.Parent
    while ($parent) {
        if ($parent -is [System.Management.Automation.Language.AssignmentStatementAst]) {
            return $parent.Left.ToString().TrimStart('$')
        }
        $parent = $parent.Parent
    }
    return $null
}

<#
.SYNOPSIS
    Asserts a module-scoped variable is disposed in OnRemove.

.DESCRIPTION
Looks for disposal of the named module-scoped variable in the module removal handler.

.PARAMETER varName
The name of the variable being checked.

.PARAMETER file
The source file containing the assignment.
#>
function global:Assert-ModuleVariableIsDisposed($varName, $file) {
    $psm1Path = Join-Path -Path (Split-Path -Path (Split-Path -Path $file.FullName)) -ChildPath "BridgeWatcher.psm1"
    $psm1Ast = [System.Management.Automation.Language.Parser]::ParseFile($psm1Path, [ref]$null, [ref]$null)
    $onRemove = $psm1Ast.FindAll({
        param($n)
        $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $n.Left.ToString() -match '\.OnRemove$'
    }, $true)

    if (-not $onRemove) {
        throw "Module-scoped variable '$varName' used but no OnRemove cleanup handler found in module script."
    }

    $bareName = $varName -replace '^(script|global):'
    foreach ($or in $onRemove) {
        $disposes = $or.Right.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.MemberExpressionAst] -and
            $n.Member.Value -in @('Dispose', 'Close') -and
            ($n.Expression.ToString() -match "\b(script:|global:)?$bareName\b")
        }, $true)
        if ($disposes) {
            return
        }
    }

    throw "Module-scoped variable '$varName' is not cleaned up in OnRemove block in module script."
}

<#
.SYNOPSIS
    Tests whether a finally block calls Dispose() or Close() on varName.

.DESCRIPTION
Inspects InvokeMemberExpressionAst nodes inside FinallyBlock for Dispose or Close calls targeting varName.

.PARAMETER finallyBlock
The StatementBlockAst of a TryStatementAst Finally clause.

.PARAMETER varName
The variable name expected to be disposed.
#>
function global:Test-FinallyDisposesVariable($finallyBlock, $varName) {
    $escaped = [regex]::Escape($varName)
    $cleanFound = $finallyBlock.FindAll({
        param($n)
        $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
        $n.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
        $n.Member.Value -in @('Dispose', 'Close') -and
        ($n.Expression.ToString() -match "\b$escaped\b")
    }, $true)
    return ($cleanFound.Count -gt 0)
}

<#
.SYNOPSIS
    Asserts a local variable is disposed in a finally block.

.DESCRIPTION
Searches enclosing TryStatementAst bodies containing node for a Finally block that disposes varName.

.PARAMETER varName
The name of the variable being checked.

.PARAMETER node
The AST node to inspect or use as the starting point of the search.
#>
function global:Assert-LocalVariableIsDisposed($varName, $node) {
    $parent = $node.Parent
    $sawTry = $false
    $sawFinally = $false
    while ($parent) {
        $isEnclosingTry = ($parent -is [System.Management.Automation.Language.TryStatementAst]) -and
            ($parent.Body.Extent.StartOffset -le $node.Extent.StartOffset) -and
            ($node.Extent.EndOffset -le $parent.Body.Extent.EndOffset)
        if ($isEnclosingTry) {
            $sawTry = $true
            if ($null -ne $parent.Finally) {
                $sawFinally = $true
                if (Test-FinallyDisposesVariable -finallyBlock $parent.Finally -varName $varName) {
                    return
                }
            }
        }
        $parent = $parent.Parent
    }

    if (-not $sawTry) {
        throw "Variable '$varName' at line $($node.Extent.StartLineNumber) is not enclosed in a try block."
    }

    if (-not $sawFinally) {
        throw "Variable '$varName' at line $($node.Extent.StartLineNumber) has a try block but lacks a finally block."
    }

    throw "Variable '$varName' at line $($node.Extent.StartLineNumber) is not cleaned up (Dispose/Close) inside an enclosing finally block."
}

<#
.SYNOPSIS
    Asserts a variable is disposed.

.DESCRIPTION
Chooses the cleanup assertion based on whether the assignment targets a module-scoped variable.

.PARAMETER varName
The name of the variable being checked.

.PARAMETER node
The AST node to inspect or use as the starting point of the search.

.PARAMETER file
The source file containing the assignment.
#>
function global:Assert-VariableIsDisposed($varName, $node, $file) {
    if (-not $varName) {
        throw "Resource at line $($node.Extent.StartLineNumber) is not assigned to a variable (leak risk)."
    }

    if ($varName -like 'script:*' -or $varName -like 'global:*') {
        Assert-ModuleVariableIsDisposed -varName $varName -file $file
    } else {
        Assert-LocalVariableIsDisposed -varName $varName -node $node
    }
}

<#
.SYNOPSIS
Extracts the type name argument from a New-Object CommandAst.

.DESCRIPTION
Reads an explicit -TypeName argument or the first positional argument from New-Object.

.PARAMETER node
The New-Object CommandAst to inspect.
#>
function global:Get-NewObjectTypeName($node) {
    for ($i = 1; $i -lt $node.CommandElements.Count; $i++) {
        $el = $node.CommandElements[$i]
        if ($el -is [System.Management.Automation.Language.CommandParameterAst] -and
            $el.ParameterName -eq 'TypeName' -and ($i + 1) -lt $node.CommandElements.Count) {
            return $node.CommandElements[$i + 1].Value
        }
    }
    if ($node.CommandElements.Count -gt 1) {
        $firstArg = $node.CommandElements[1]
        if ($firstArg -isnot [System.Management.Automation.Language.CommandParameterAst]) {
            if ($null -ne $firstArg.Value) { return $firstArg.Value }
            return $firstArg.ToString()
        }
    }
    return $null
}

<#
.SYNOPSIS
Collects all audited IDisposable acquisition AST nodes from a parsed script AST.

.DESCRIPTION
Finds New-Object allocations, ::new() constructor calls (including Mutex and FileStream), audited type references, GetResponse()/GetResponseStream() method calls, and Wait-BridgePathLock lock-stream acquisitions at their callers.

.PARAMETER ast
The parsed script AST to inspect.
#>
function global:Get-AuditedDisposableTargetNode($ast) {
    $auditedTypePattern = '\b(HttpWebRequest|HttpWebResponse|WebClient|StreamReader|StreamWriter|Mutex|FileStream)\b'
    $targetNodes = [System.Collections.Generic.List[System.Management.Automation.Language.Ast]]::new()

    $newObjectNodes = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -eq 'New-Object'
    }, $true)
    foreach ($node in $newObjectNodes) {
        $typeName = Get-NewObjectTypeName -node $node
        if ($typeName -and $typeName -match $auditedTypePattern) {
            $targetNodes.Add($node)
        }
    }

    $constructorNodes = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
        $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
        $node.Member.Value -eq 'new' -and
        $node.Expression -is [System.Management.Automation.Language.TypeExpressionAst] -and
        $node.Expression.TypeName.FullName -match $auditedTypePattern
    }, $true)
    foreach ($node in $constructorNodes) { $targetNodes.Add($node) }

    $typeNodes = $ast.FindAll({
        param($node)
        ($node -is [System.Management.Automation.Language.TypeExpressionAst] -or
         $node -is [System.Management.Automation.Language.TypeConstraintAst] -or
         $node -is [System.Management.Automation.Language.ConvertExpressionAst]) -and
        $node.TypeName.FullName -match '\b(HttpWebRequest|HttpWebResponse|WebClient|StreamReader|StreamWriter)\b'
    }, $true)
    foreach ($node in $typeNodes) { $targetNodes.Add($node) }

    $methodNodes = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
        $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
        $node.Member.Value -in @('GetResponse', 'GetResponseStream')
    }, $true)
    foreach ($node in $methodNodes) { $targetNodes.Add($node) }

    $lockCalls = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -eq 'Wait-BridgePathLock'
    }, $true)
    foreach ($node in $lockCalls) { $targetNodes.Add($node) }

    return $targetNodes.ToArray()
}

<#
.SYNOPSIS
Runs the disposable resource cleanup audit against every audited acquisition node in Ast.

.DESCRIPTION
Shared audit entry point invoked for both tracked BridgeWatcher source files and adversarial test fixtures.

.PARAMETER ast
The parsed script AST to audit.

.PARAMETER file
Optional FileInfo used for module-scoped OnRemove lookup.
#>
function global:Invoke-DisposableCleanupAudit($ast, $file) {
    $targetNodes = @(Get-AuditedDisposableTargetNode -ast $ast)
    foreach ($node in $targetNodes) {
        $varName = Find-AssignmentVariable -node $node
        Assert-VariableIsDisposed -varName $varName -node $node -file $file
    }
}

Describe -Name "Disposable Resource Cleanup Review" -Fixture {
    Context -Name "Audit Source Files" -Fixture {
        It -Name "Should properly dispose of audited IDisposable resources in <Name>" -ForEach $script:Files -Test {
            $file = $_
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
            Invoke-DisposableCleanupAudit -ast $ast -file $file
        }
    }

    Context -Name "Constructor Audit Adversarial Verification" -Fixture {
        It -Name "Rejects undisposed Mutex, FileStream, GetResponse(), and Wait-BridgePathLock acquisitions through the shared audit entry point" -Test {
            $samples = @(
                @'
function Test-MutexLeak {
    $m = [System.Threading.Mutex]::new($false, 'bw-test')
}
'@,
                @'
function Test-FileStreamLeak {
    $fs = [System.IO.FileStream]::new('a.tmp', [System.IO.FileMode]::Open)
}
'@,
                @'
function Test-LockCallerLeak {
    $lockStream = Wait-BridgePathLock -Prefix 'Test' -PathKey 'a.log' -TimeoutSeconds 5
}
'@,
                @'
function Test-ResponseCallLeak {
    $resp = $req.GetResponse()
}
'@
            )
            foreach ($sample in $samples) {
                $ast = [System.Management.Automation.Language.Parser]::ParseInput($sample, [ref]$null, [ref]$null)
                { Invoke-DisposableCleanupAudit -ast $ast -file $null } | Should -Throw
            }
        }

        It -Name "Accepts properly disposed Mutex, FileStream, GetResponse(), Wait-BridgePathLock callers, and plain GetResponse property reads" -Test {
            $valid = @'
function Test-ProperCleanup {
    $m = $null
    $fs = $null
    $lockStream = $null
    $resp = $null
    try {
        $m = [System.Threading.Mutex]::new($false, 'bw-test')
        $fs = [System.IO.FileStream]::new('a.tmp', [System.IO.FileMode]::Open)
        $lockStream = Wait-BridgePathLock -Prefix 'Test' -PathKey 'a.log' -TimeoutSeconds 5
        $resp = $req.GetResponse()
        $state = $result.GetResponse
    } finally {
        if ($null -ne $resp) { $resp.Dispose() }
        if ($null -ne $lockStream) { $lockStream.Dispose() }
        if ($null -ne $fs) { $fs.Dispose() }
        if ($null -ne $m) { $m.Dispose() }
    }
}
'@
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($valid, [ref]$null, [ref]$null)
            { Invoke-DisposableCleanupAudit -ast $ast -file $null } | Should -Not -Throw
        }
    }
}
