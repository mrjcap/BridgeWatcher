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
    Asserts a local variable is disposed in a finally block.

.DESCRIPTION
Searches the enclosing code for a finally block that disposes the variable.

.PARAMETER varName
The name of the variable being checked.

.PARAMETER node
The AST node to inspect or use as the starting point of the search.
#>
function global:Assert-LocalVariableIsDisposed($varName, $node) {
    $parent = $node.Parent
    $tryAst = $null
    while ($parent) {
        if ($parent -is [System.Management.Automation.Language.TryStatementAst]) {
            $tryAst = $parent
            break
        }
        $parent = $parent.Parent
    }

    if (-not $tryAst) {
        throw "Variable '$varName' at line $($node.Extent.StartLineNumber) is not enclosed in a try block."
    }

    if (-not $tryAst.FinallyBlock) {
        throw "Variable '$varName' at line $($node.Extent.StartLineNumber) has a try block but lacks a finally block."
    }

    $cleanFound = $tryAst.FinallyBlock.FindAll({
        param($n)
        $n -is [System.Management.Automation.Language.MemberExpressionAst] -and
        $n.Member.Value -in @('Dispose', 'Close') -and
        ($n.Expression.ToString() -match "\b$varName\b")
    }, $true)

    if (-not $cleanFound) {
        throw "Variable '$varName' is not cleaned up (Dispose/Close) inside the finally block of the try statement at line $($tryAst.Extent.StartLineNumber)."
    }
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

Describe -Name "Disposable Resource Cleanup Review" -Fixture {
    Context -Name "Audit Source Files" -Fixture {
        It -Name "Should properly dispose of audited IDisposable resources in <Name>" -ForEach $script:Files -Test {
            $file = $_
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)

            $newObjectNodes = $ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'New-Object'
            }, $true)

            $targetNodes = @()
            foreach ($node in $newObjectNodes) {
                $typeName = $null
                for ($i = 1; $i -lt $node.CommandElements.Count; $i++) {
                    $el = $node.CommandElements[$i]
                    if ($el -is [System.Management.Automation.Language.CommandParameterAst]) {
                        if ($el.ParameterName -eq 'TypeName' -and ($i + 1) -lt $node.CommandElements.Count) {
                            $typeName = $node.CommandElements[$i+1].Value
                            break
                        }
                    }
                }
                if ($null -eq $typeName -and $node.CommandElements.Count -gt 1) {
                    $firstArg = $node.CommandElements[1]
                    if ($firstArg -isnot [System.Management.Automation.Language.CommandParameterAst]) {
                        if ($null -ne $firstArg.Value) {
                            $typeName = $firstArg.Value
                        } else {
                            $typeName = $firstArg.ToString()
                        }
                    }
                }
                if ($typeName -and $typeName -match '\b(HttpWebRequest|HttpWebResponse|WebClient|StreamReader|StreamWriter|Mutex|FileStream)\b') {
                    $targetNodes += $node
                }
            }

            $constructorNodes = $ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $node.Member.Value -eq 'new' -and
                $node.Expression -is [System.Management.Automation.Language.TypeExpressionAst] -and
                $node.Expression.TypeName.FullName -match '\b(HttpWebRequest|HttpWebResponse|WebClient|StreamReader|StreamWriter|Mutex|FileStream)\b'
            }, $true)
            $targetNodes += $constructorNodes

            $typeNodes = $ast.FindAll({
                param($node)
                ($node -is [System.Management.Automation.Language.TypeExpressionAst] -or
                 $node -is [System.Management.Automation.Language.TypeConstraintAst] -or
                 $node -is [System.Management.Automation.Language.ConvertExpressionAst]) -and
                $node.TypeName.FullName -match '\b(HttpWebRequest|HttpWebResponse|WebClient|StreamReader|StreamWriter)\b'
            }, $true)
            $targetNodes += $typeNodes

            $methodNodes = $ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.MemberExpressionAst] -and
                $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $node.Member.Value -in @('GetResponse', 'GetResponseStream')
            }, $true)
            $targetNodes += $methodNodes

            foreach ($node in $targetNodes) {
                $varName = Find-AssignmentVariable -node $node
                Assert-VariableIsDisposed -varName $varName -node $node -file $file
            }
        }
    }

    Context -Name "Constructor Audit Adversarial Verification" -Fixture {
        It -Name "Detects undisposed Mutex and FileStream ::new() constructor allocations" -Test {
            $sample = @'
function Test-Leak {
    $m = [System.Threading.Mutex]::new($false, 'bw-test')
    $fs = [System.IO.FileStream]::new('a.tmp', [System.IO.FileMode]::Open)
}
'@
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($sample, [ref]$null, [ref]$null)
            $ctors = @($ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $node.Member.Value -eq 'new' -and
                $node.Expression -is [System.Management.Automation.Language.TypeExpressionAst] -and
                $node.Expression.TypeName.FullName -match '\b(HttpWebRequest|HttpWebResponse|WebClient|StreamReader|StreamWriter|Mutex|FileStream)\b'
            }, $true))
            $ctors.Count | Should -Be -ExpectedValue 2
            foreach ($ctor in $ctors) {
                $varName = Find-AssignmentVariable -node $ctor
                { Assert-LocalVariableIsDisposed -varName $varName -node $ctor } | Should -Throw
            }
        }
    }
}
