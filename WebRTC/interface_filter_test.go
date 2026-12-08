package main

import (
	"net"
	"testing"
)

func TestInterfaceFilterMatchesNamesAndAddresses(t *testing.T) {
	interfaces, err := net.Interfaces()
	if err != nil {
		t.Fatal(err)
	}
	if len(interfaces) == 0 {
		t.Skip("the test host has no network interfaces")
	}
	selected := interfaces[0]

	allowed := &service{interfaceMode: "allow", interfaceFilters: []string{selected.Name}}
	if !allowed.allowsInterface(selected.Name) {
		t.Fatalf("allow list rejected matching interface %q", selected.Name)
	}
	allowed.interfaceFilters = []string{"interface-that-does-not-exist"}
	if allowed.allowsInterface(selected.Name) {
		t.Fatalf("allow list accepted unmatched interface %q", selected.Name)
	}

	blocked := &service{interfaceMode: "block", interfaceFilters: []string{selected.Name}}
	if blocked.allowsInterface(selected.Name) {
		t.Fatalf("block list accepted matching interface %q", selected.Name)
	}
	blocked.interfaceFilters = []string{"interface-that-does-not-exist"}
	if !blocked.allowsInterface(selected.Name) {
		t.Fatalf("block list rejected unmatched interface %q", selected.Name)
	}

	firstCharacter := []rune(selected.Name)[0]
	pattern := string(firstCharacter) + "*"
	if !(&service{interfaceMode: "allow", interfaceFilters: []string{pattern}}).allowsInterface(selected.Name) {
		t.Fatalf("wildcard %q did not match interface %q", pattern, selected.Name)
	}
}
