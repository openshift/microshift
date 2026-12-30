package main

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"

	"github.com/BurntSushi/toml"
	"go.podman.io/storage/pkg/configfile"
	"go.podman.io/storage/types"
)

const (
	// Private storage configuration generated for CRI-O from the split
	// vendor defaults. Podman and other tools keep reading the standard
	// locations.
	crioStorageConf = "etc/crio/storage.conf"
	crioStorageUnit = "etc/systemd/system/crio.service.d/20-storage-compat.conf"
	crioStorageEnv  = "[Service]\nEnvironment=\"CONTAINERS_STORAGE_CONF=/etc/crio/storage.conf\"\n"
)

// configureStorage generates a single storage configuration compatible
// with older CRI-O builds from the split containers-common 6.0 defaults.
func configureStorage(root string) error {
	// A complete local configuration is read by CRI-O directly and must
	// not be extended with vendor defaults.
	localBase := filepath.Join(root, localConfigDir, "storage.conf")
	localExists, err := pathExists(localBase)
	if err != nil {
		return err
	}
	if localExists {
		infof("Preserving existing %s", localBase)
		return nil
	}
	// Without drop-ins CRI-O reads the vendor file on its own.
	hasDropIns, err := hasStorageDropInDirs(root)
	if err != nil {
		return err
	}
	if !hasDropIns {
		infof("No storage configuration drop-ins to merge")
		return nil
	}

	// Never replace an existing private configuration or an
	// administrator-managed service drop-in.
	dest := filepath.Join(root, crioStorageConf)
	destExists, err := pathExists(dest)
	if err != nil {
		return err
	}
	if destExists {
		infof("Preserving existing %s", dest)
		return nil
	}
	unit := filepath.Join(root, crioStorageUnit)
	unitExists, err := pathExists(unit)
	if err != nil {
		return err
	}
	if unitExists {
		content, err := os.ReadFile(unit)
		if err != nil {
			return err
		}
		if string(content) != crioStorageEnv {
			infof("Preserving existing %s", unit)
			return nil
		}
	}

	config, sourceKeys, err := loadStorageConfig(root)
	if err != nil {
		return err
	}

	content, err := encodeStorage(config, sourceKeys)
	if err != nil {
		return err
	}

	if err := publishFile(dest, content); err != nil {
		return err
	}
	infof("Generated %s", dest)

	if !unitExists {
		if err := publishFile(unit, []byte(crioStorageEnv)); err != nil {
			// A retry must not mistake our incomplete setup for an override.
			return errors.Join(err, os.Remove(dest))
		}
		infof("Installed %s", unit)
	}
	return nil
}

func hasStorageDropInDirs(root string) (bool, error) {
	found := false
	for _, dir := range []string{vendorConfigDir, localConfigDir} {
		for _, name := range []string{"storage.conf.d", "storage.rootful.conf.d"} {
			path := filepath.Join(root, dir, name)
			info, err := os.Stat(path)
			if os.IsNotExist(err) {
				continue
			}
			if err != nil {
				return false, err
			}
			if !info.IsDir() {
				return false, fmt.Errorf("expected a storage drop-in directory: %s", path)
			}
			found = true
		}
	}
	return found, nil
}

// loadStorageConfig merges the system storage configuration exactly like
// containers/storage v1.63 does.
func loadStorageConfig(root string) (types.TomlConfig, map[string]toml.Key, error) {
	var config types.TomlConfig
	sourceKeys := make(map[string]toml.Key)

	// Only system configuration may contribute to the merge. Neutralize
	// the user-level lookup paths of the installer environment.
	if err := os.Setenv("XDG_CONFIG_HOME", "/nonexistent"); err != nil {
		return config, nil, err
	}

	files := configfile.Read(&configfile.File{
		Name:                         "storage",
		Extension:                    "conf",
		UserId:                       0,
		RootForImplicitAbsolutePaths: root,
		ErrorIfNotFound:              true,
	})
	// Decode into the same struct in the native loader's order, but reject
	// keys the typed decoder would otherwise silently drop.
	for file, err := range files {
		if err != nil {
			return config, nil, fmt.Errorf("loading storage configuration: %w", err)
		}
		metadata, err := toml.NewDecoder(file.Reader).Decode(&config)
		if err != nil {
			return config, nil, fmt.Errorf("decoding storage configuration %s: %w", file.Name, err)
		}
		for _, key := range metadata.Undecoded() {
			if !isAppendAttribute(key) {
				return config, nil, fmt.Errorf("unrecognized storage configuration key in %s: %s", file.Name, key)
			}
		}
		for _, key := range metadata.Keys() {
			if !isAppendAttribute(key) {
				// TOML may omit parent tables from the metadata when
				// only a nested table was declared.
				for i := 1; i <= len(key); i++ {
					path := key[:i]
					sourceKeys[path.String()] = path
				}
			}
		}
	}

	// The parser resolved the "append" attribute semantics into the
	// final values. Drop the attributes so that the merged configuration
	// can be compared against its serialized form and so that no
	// containers/storage v1.63 extension remains in the result.
	config.Storage.DriverPriority.Attributes.Append = nil
	config.Storage.Options.AdditionalImageStores.Attributes.Append = nil
	config.Storage.Options.AdditionalLayerStores.Attributes.Append = nil
	return config, sourceKeys, nil
}

// Slice.UnmarshalTOML validates these attributes itself. They are consumed
// during merging and cannot appear in the legacy output.
func isAppendAttribute(key toml.Key) bool {
	switch key.String() {
	case "storage.driver_priority.append", "storage.options.additionalimagestores.append",
		"storage.options.additionallayerstores.append":
		return true
	default:
		return false
	}
}

// encodeStorage serializes a merged storage configuration in a form that
// older CRI-O builds can read, with the same settings and explicit keys.
func encodeStorage(config types.TomlConfig, sourceKeys map[string]toml.Key) ([]byte, error) {
	var buf bytes.Buffer
	if err := toml.NewEncoder(&buf).Encode(legacyValue(reflect.ValueOf(config), nil, sourceKeys)); err != nil {
		return nil, fmt.Errorf("encoding merged storage configuration: %w", err)
	}
	var decoded types.TomlConfig
	metadata, err := toml.Decode(buf.String(), &decoded)
	if err != nil {
		return nil, fmt.Errorf("validating merged storage configuration: %w", err)
	}
	for name, key := range sourceKeys {
		if !metadata.IsDefined(key...) {
			return nil, fmt.Errorf("merged storage configuration omitted key %s", name)
		}
	}
	if !reflect.DeepEqual(config, decoded) {
		return nil, fmt.Errorf("merged storage configuration does not round-trip")
	}
	return buf.Bytes(), nil
}

// legacyValue converts a parsed configuration into a value tree that
// BurntSushi's encoder serializes in a form older readers understand.
// Attributed arrays (configfile.Slice, a containers/storage v1.63
// extension whose parser already resolved the "append" semantics) become
// plain string arrays. Explicit keys are emitted even if their final value
// is empty or zero.
func legacyValue(value reflect.Value, prefix toml.Key, sourceKeys map[string]toml.Key) any {
	if value.Type() == reflect.TypeOf(configfile.Slice{}) {
		values := value.Interface().(configfile.Slice).Values
		if values == nil {
			values = []string{}
		}
		return values
	}
	if value.Kind() != reflect.Struct {
		return value.Interface()
	}

	table := map[string]any{}
	structType := value.Type()
	for i := range structType.NumField() {
		field := structType.Field(i)
		tag, options, _ := strings.Cut(field.Tag.Get("toml"), ",")
		if tag == "-" {
			continue
		}
		if tag == "" && field.Anonymous {
			// Embedded structs without a TOML name contribute
			// their fields to the enclosing table.
			if embedded, ok := legacyValue(value.Field(i), prefix, sourceKeys).(map[string]any); ok {
				for name, item := range embedded {
					table[name] = item
				}
			}
			continue
		}
		if tag == "" {
			tag = field.Name
		}
		key := append(prefix, tag)
		_, explicit := sourceKeys[key.String()]
		if !explicit && slices.Contains(strings.Split(options, ","), "omitempty") && value.Field(i).IsZero() {
			continue
		}
		item := legacyValue(value.Field(i), key, sourceKeys)
		if nested, ok := item.(map[string]any); ok && !explicit && len(nested) == 0 {
			continue
		}
		table[tag] = item
	}
	return table
}
