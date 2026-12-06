//! Pure-Rust Audio Deep Probe v3 (WAV 144-Window Seek / BWF / iXML / ACID / SMPL / LIST INFO /
//! AIFF / CAF / FLAC / OGG / MP3 ID3v2 / UCS v8.2 / Camelot Key).

use std::io::{Read, Seek, SeekFrom};
use trove_conditions::normalize_key_to_camelot;

use super::io::truncate_utf8_prefix;
use super::{AudioProbeMeta, MediaMetaProbe};

/// Compact static UCS v8.2 CatID lookup table: `(CatID, Category, SubCategory)`.
const UCS_V82_CATIDS: &[(&str, &str, &str)] = &[
    ("AIRBlow", "Air", "Blow"),
    ("AIRBrst", "Air", "Burst"),
    ("AIRHiss", "Air", "Hiss"),
    ("AIRMisc", "Air", "Misc"),
    ("AIRPuff", "Air", "Puff"),
    ("AIRSuct", "Air", "Suction"),
    ("ALRMBell", "Alarms", "Bell"),
    ("ALRMBuzz", "Alarms", "Buzzer"),
    ("ALRMClck", "Alarms", "Clock"),
    ("ALRMMisc", "Alarms", "Misc"),
    ("ALRMSirn", "Alarms", "Siren"),
    ("AMBIAir", "Ambience", "Air"),
    ("AMBIBird", "Ambience", "Birdsong"),
    ("AMBICity", "Ambience", "City"),
    ("AMBIDsrt", "Ambience", "Desert"),
    ("AMBIFarm", "Ambience", "Farm"),
    ("AMBIFors", "Ambience", "Forest"),
    ("AMBIMark", "Ambience", "Market"),
    ("AMBIMisc", "Ambience", "Misc"),
    ("AMBINaut", "Ambience", "Nautical"),
    ("AMBIOff", "Ambience", "Office"),
    ("AMBIPubl", "Ambience", "Public Place"),
    ("AMBIRoom", "Ambience", "Room Tone"),
    ("AMBIRurl", "Ambience", "Rural"),
    ("AMBISub", "Ambience", "Suburban"),
    ("AMBITraf", "Ambience", "Traffic"),
    ("AMBITrop", "Ambience", "Tropical"),
    ("AMBIUndw", "Ambience", "Underwater"),
    ("AMBIUrbn", "Ambience", "Urban"),
    ("ANIMCat", "Animals", "Cat"),
    ("ANIMDog", "Animals", "Dog"),
    ("ANIMFarm", "Animals", "Farm"),
    ("ANIMHors", "Animals", "Horse"),
    ("ANIMInsc", "Animals", "Insect"),
    ("ANIMMisc", "Animals", "Misc"),
    ("ANIMWild", "Animals", "Wild"),
    ("BELLChur", "Bells", "Church"),
    ("BELLDoor", "Bells", "Doorbell"),
    ("BELLHand", "Bells", "Handbell"),
    ("BELLMisc", "Bells", "Misc"),
    ("BIRDCrow", "Birds", "Crow"),
    ("BIRDFowl", "Birds", "Fowl"),
    ("BIRDMisc", "Birds", "Misc"),
    ("BIRDPrey", "Birds", "Prey"),
    ("BIRDSong", "Birds", "Songbird"),
    ("BIRDTrop", "Birds", "Tropical"),
    ("BOATComb", "Boats", "Combustion"),
    ("BOATElec", "Boats", "Electric"),
    ("BOATMisc", "Boats", "Misc"),
    ("BOATMotr", "Boats", "Motorboat"),
    ("BOATRow", "Boats", "Rowboat"),
    ("BOATSail", "Boats", "Sailboat"),
    ("BOATShip", "Boats", "Ship"),
    ("CLCKChme", "Clocks", "Chime"),
    ("CLCKMech", "Clocks", "Mechanical"),
    ("CLCKTick", "Clocks", "Tick"),
    ("CLTHFlap", "Cloth", "Flap"),
    ("CLTHMvmt", "Cloth", "Movement"),
    ("CLTHRip", "Cloth", "Rip"),
    ("CMPTData", "Computers", "Data"),
    ("CMPTKeyb", "Computers", "Keyboard"),
    ("CMPTMisc", "Computers", "Misc"),
    ("CMPTMous", "Computers", "Mouse"),
    ("COMMCell", "Communications", "Cellphone"),
    ("COMMMisc", "Communications", "Misc"),
    ("COMMRad", "Communications", "Radio"),
    ("COMMTel", "Communications", "Telephone"),
    ("CRTNBoing", "Cartoon", "Boing"),
    ("CRTNBonk", "Cartoon", "Bonk"),
    ("CRTNMisc", "Cartoon", "Misc"),
    ("CRTNPops", "Cartoon", "Pops"),
    ("CRTNWhis", "Cartoon", "Whistle"),
    ("CRWDAppl", "Crowds", "Applause"),
    ("CRWDChrs", "Crowds", "Cheer"),
    ("CRWDLagh", "Crowds", "Laugh"),
    ("CRWDMisc", "Crowds", "Misc"),
    ("CRWDPanc", "Crowds", "Panic"),
    ("CRWDReac", "Crowds", "Reaction"),
    ("CRWDSprt", "Crowds", "Sport"),
    ("CRWDTalk", "Crowds", "Walla"),
    ("DESTCrsh", "Destruction", "Crash"),
    ("DESTDebr", "Destruction", "Debris"),
    ("DESTMisc", "Destruction", "Misc"),
    ("DOORAuto", "Doors", "Automatic"),
    ("DOORCab", "Doors", "Cabinet"),
    ("DOORCar", "Doors", "Car"),
    ("DOORCrek", "Doors", "Creak"),
    ("DOORElev", "Doors", "Elevator"),
    ("DOORGate", "Doors", "Gate"),
    ("DOORGls", "Doors", "Glass"),
    ("DOORKnck", "Doors", "Knock"),
    ("DOORMetl", "Doors", "Metal"),
    ("DOORMisc", "Doors", "Misc"),
    ("DOORSlid", "Doors", "Sliding"),
    ("DOORWood", "Doors", "Wood"),
    ("DSGNBass", "Designed", "Bass Dive"),
    ("DSGNBoom", "Designed", "Boom"),
    ("DSGNBram", "Designed", "Braam"),
    ("DSGNDron", "Designed", "Drone"),
    ("DSGNErie", "Designed", "Eerie"),
    ("DSGNImpt", "Designed", "Impact"),
    ("DSGNMisc", "Designed", "Misc"),
    ("DSGNMrph", "Designed", "Morph"),
    ("DSGNRisr", "Designed", "Riser"),
    ("DSGNRytm", "Designed", "Rhythmic"),
    ("DSGNStng", "Designed", "Stinger"),
    ("DSGNSynt", "Designed", "Synth"),
    ("DSGNTran", "Designed", "Transition"),
    ("DSGNVoc", "Designed", "Vocal"),
    ("ELECArc", "Electricity", "Arc"),
    ("ELECBuzz", "Electricity", "Buzz"),
    ("ELECHum", "Electricity", "Hum"),
    ("ELECMisc", "Electricity", "Misc"),
    ("ELECSprk", "Electricity", "Sparks"),
    ("ELECStat", "Electricity", "Static"),
    ("EXPLBig", "Explosions", "Big"),
    ("EXPLBoom", "Explosions", "Boom"),
    ("EXPLDebr", "Explosions", "Debris"),
    ("EXPLDist", "Explosions", "Distant"),
    ("EXPLFire", "Explosions", "Fireball"),
    ("EXPLGren", "Explosions", "Grenade"),
    ("EXPLMisc", "Explosions", "Misc"),
    ("EXPLReal", "Explosions", "Real"),
    ("EXPLSmll", "Explosions", "Small"),
    ("FEETConc", "Footsteps", "Concrete"),
    ("FEETDirt", "Footsteps", "Dirt"),
    ("FEETGras", "Footsteps", "Grass"),
    ("FEETGrvl", "Footsteps", "Gravel"),
    ("FEETMetl", "Footsteps", "Metal"),
    ("FEETMisc", "Footsteps", "Misc"),
    ("FEETSnow", "Footsteps", "Snow"),
    ("FEETWatr", "Footsteps", "Water"),
    ("FEETWood", "Footsteps", "Wood"),
    ("FIREBrn", "Fire", "Burn"),
    ("FIRECrkl", "Fire", "Crackle"),
    ("FIREMisc", "Fire", "Misc"),
    ("FIRETrch", "Fire", "Torch"),
    ("FIREWhsh", "Fire", "Whoosh"),
    ("FOLYClth", "Foley", "Cloth"),
    ("FOLYFeet", "Foley", "Feet"),
    ("FOLYHand", "Foley", "Hands"),
    ("FOLYMisc", "Foley", "Misc"),
    ("FOLYProp", "Foley", "Props"),
    ("FOODCook", "Food & Drink", "Cooking"),
    ("FOODEat", "Food & Drink", "Eating"),
    ("FOODMisc", "Food & Drink", "Misc"),
    ("FOODPour", "Food & Drink", "Pouring"),
    ("GLASBrk", "Glass", "Break"),
    ("GLASCrsh", "Glass", "Crash"),
    ("GLASImpt", "Glass", "Impact"),
    ("GLASMisc", "Glass", "Misc"),
    ("GLASShrt", "Glass", "Shatter"),
    ("GUNAuto", "Guns", "Automatic"),
    ("GUNCann", "Guns", "Cannon"),
    ("GUNHand", "Guns", "Handgun"),
    ("GUNMech", "Guns", "Mechanism"),
    ("GUNMisc", "Guns", "Misc"),
    ("GUNRifl", "Guns", "Rifle"),
    ("GUNShot", "Guns", "Shotgun"),
    ("HORNAir", "Horns", "Air Horn"),
    ("HORNCar", "Horns", "Car Horn"),
    ("HORNMisc", "Horns", "Misc"),
    ("HORNShip", "Horns", "Ship Horn"),
    ("HORNTrn", "Horns", "Train Horn"),
    ("HUMNBrth", "Human", "Breath"),
    ("HUMNCogh", "Human", "Cough"),
    ("HUMNCry", "Human", "Cry"),
    ("HUMNGrnt", "Human", "Grunt"),
    ("HUMNLagh", "Human", "Laugh"),
    ("HUMNMisc", "Human", "Misc"),
    ("HUMNScre", "Human", "Scream"),
    ("ICECrk", "Ice", "Crack"),
    ("ICEImpt", "Ice", "Impact"),
    ("ICEMisc", "Ice", "Misc"),
    ("LASRBeam", "Lasers", "Beam"),
    ("LASRBlst", "Lasers", "Blast"),
    ("LASRGun", "Lasers", "Gun"),
    ("LASRMisc", "Lasers", "Misc"),
    ("LIQDBubl", "Liquid & Mud", "Bubbles"),
    ("LIQDDrip", "Liquid & Mud", "Drip"),
    ("LIQDMisc", "Liquid & Mud", "Misc"),
    ("LIQDPour", "Liquid & Mud", "Pour"),
    ("LIQDSpls", "Liquid & Mud", "Splash"),
    ("MACHFact", "Machines", "Factory"),
    ("MACHInd", "Machines", "Industrial"),
    ("MACHMisc", "Machines", "Misc"),
    ("MAGCCast", "Magic", "Cast"),
    ("MAGCMisc", "Magic", "Misc"),
    ("MAGCShmr", "Magic", "Shimmer"),
    ("MAGCSpll", "Magic", "Spell"),
    ("MECHClck", "Mechanical", "Click"),
    ("MECHGear", "Mechanical", "Gear"),
    ("MECHHydr", "Mechanical", "Hydraulic"),
    ("MECHLtch", "Mechanical", "Latch"),
    ("MECHMisc", "Mechanical", "Misc"),
    ("MECHPneu", "Mechanical", "Pneumatic"),
    ("MECHServ", "Mechanical", "Servo"),
    ("MECHSwtc", "Mechanical", "Switch"),
    ("METLClnk", "Metal", "Clank"),
    ("METLCrsh", "Metal", "Crash"),
    ("METLImpt", "Metal", "Impact"),
    ("METLMisc", "Metal", "Misc"),
    ("METLScrp", "Metal", "Scrape"),
    ("METLSque", "Metal", "Squeak"),
    ("MOTRComb", "Motors", "Combustion"),
    ("MOTRElec", "Motors", "Electric"),
    ("MOTRMisc", "Motors", "Misc"),
    ("MUSCBass", "Musical", "Bass"),
    ("MUSCBras", "Musical", "Brass"),
    ("MUSCDrum", "Musical", "Drums"),
    ("MUSCGuit", "Musical", "Guitar"),
    ("MUSCInst", "Musical", "Instrument"),
    ("MUSCKeyb", "Musical", "Keyboard"),
    ("MUSCLoop", "Musical", "Loop"),
    ("MUSCMisc", "Musical", "Misc"),
    ("MUSCPerc", "Musical", "Percussion"),
    ("MUSCStr", "Musical", "Strings"),
    ("MUSCSynt", "Musical", "Synth"),
    ("MUSCVoc", "Musical", "Vocal"),
    ("NATRMisc", "Natural Disaster", "Misc"),
    ("NATRQuak", "Natural Disaster", "Earthquake"),
    ("OBJImpt", "Objects", "Impact"),
    ("OBJMisc", "Objects", "Misc"),
    ("OBJMvmt", "Objects", "Movement"),
    ("PAPRCrum", "Paper", "Crumple"),
    ("PAPRFlip", "Paper", "Flip"),
    ("PAPRMisc", "Paper", "Misc"),
    ("PAPRTeer", "Paper", "Tear"),
    ("PLASCrsh", "Plastic", "Crash"),
    ("PLASImpt", "Plastic", "Impact"),
    ("PLASMisc", "Plastic", "Misc"),
    ("RAINConc", "Rain", "Concrete"),
    ("RAINDrzl", "Rain", "Drizzle"),
    ("RAINHvy", "Rain", "Heavy"),
    ("RAINInt", "Rain", "Interior"),
    ("RAINLt", "Rain", "Light"),
    ("RAINMetl", "Rain", "Metal"),
    ("RAINMisc", "Rain", "Misc"),
    ("RAINRoof", "Rain", "Roof"),
    ("RAINVege", "Rain", "Vegetation"),
    ("ROBTBeep", "Robots", "Beep"),
    ("ROBTMisc", "Robots", "Misc"),
    ("ROBTMvmt", "Robots", "Movement"),
    ("ROBTVoc", "Robots", "Vocal"),
    ("ROCKCrsh", "Rocks", "Crash"),
    ("ROCKFall", "Rocks", "Fall"),
    ("ROCKImpt", "Rocks", "Impact"),
    ("ROCKMisc", "Rocks", "Misc"),
    ("SCIFAlrm", "Sci-Fi", "Alarm"),
    ("SCIFComp", "Sci-Fi", "Computer"),
    ("SCIFDoor", "Sci-Fi", "Door"),
    ("SCIFDron", "Sci-Fi", "Drone"),
    ("SCIFEngn", "Sci-Fi", "Engine"),
    ("SCIFMisc", "Sci-Fi", "Misc"),
    ("SCIFShip", "Sci-Fi", "Spaceship"),
    ("SCIFUI", "Sci-Fi", "User Interface"),
    ("SCIFWeap", "Sci-Fi", "Weapon"),
    ("SWSHAir", "Swooshes", "Air"),
    ("SWSHFast", "Swooshes", "Fast"),
    ("SWSHMisc", "Swooshes", "Misc"),
    ("SWSHSlow", "Swooshes", "Slow"),
    ("SWSHWeap", "Swooshes", "Weapon"),
    ("THUNClap", "Thunder", "Clap"),
    ("THUNDist", "Thunder", "Distant"),
    ("THUNMisc", "Thunder", "Misc"),
    ("THUNRoll", "Thunder", "Rolling"),
    ("THUNStrk", "Thunder", "Strike"),
    ("TOOLDril", "Tools", "Drill"),
    ("TOOLHamr", "Tools", "Hammer"),
    ("TOOLHand", "Tools", "Hand Tool"),
    ("TOOLMisc", "Tools", "Misc"),
    ("TOOLPwr", "Tools", "Power Tool"),
    ("TOOLSaw", "Tools", "Saw"),
    ("TRNDsel", "Trains", "Diesel"),
    ("TRNElec", "Trains", "Electric"),
    ("TRNFrgt", "Trains", "Freight"),
    ("TRNMisc", "Trains", "Misc"),
    ("TRNPass", "Trains", "Passenger"),
    ("TRNStm", "Trains", "Steam"),
    ("TRNSubw", "Trains", "Subway"),
    ("USERBeep", "User Interface", "Beep"),
    ("USERClck", "User Interface", "Click"),
    ("USERMisc", "User Interface", "Misc"),
    ("USERNotf", "User Interface", "Notification"),
    ("VEHAcft", "Vehicles", "Aircraft"),
    ("VEHBike", "Vehicles", "Motorbike"),
    ("VEHBycl", "Vehicles", "Bicycle"),
    ("VEHCar", "Vehicles", "Car"),
    ("VEHHeli", "Vehicles", "Helicopter"),
    ("VEHMisc", "Vehicles", "Misc"),
    ("VEHMoto", "Vehicles", "Motorcycle"),
    ("VEHRace", "Vehicles", "Race Car"),
    ("VEHTrck", "Vehicles", "Truck"),
    ("VOICAdlt", "Voices", "Adult"),
    ("VOICChld", "Voices", "Child"),
    ("VOICComs", "Voices", "Comms"),
    ("VOICFema", "Voices", "Female"),
    ("VOICMale", "Voices", "Male"),
    ("VOICMisc", "Voices", "Misc"),
    ("VOICMnst", "Voices", "Monster"),
    ("WATRBubl", "Water", "Bubbles"),
    ("WATRFlow", "Water", "Flow"),
    ("WATRLake", "Water", "Lake"),
    ("WATRMisc", "Water", "Misc"),
    ("WATROcn", "Water", "Ocean"),
    ("WATRPour", "Water", "Pour"),
    ("WATRRivr", "Water", "River"),
    ("WATRSpls", "Water", "Splash"),
    ("WATRStrm", "Water", "Stream"),
    ("WATRUndw", "Water", "Underwater"),
    ("WATRWav", "Water", "Waves"),
    ("WEAPArw", "Weapons", "Arrow"),
    ("WEAPAx", "Weapons", "Axe"),
    ("WEAPBlnt", "Weapons", "Blunt"),
    ("WEAPKnif", "Weapons", "Knife"),
    ("WEAPMisc", "Weapons", "Misc"),
    ("WEAPSwrd", "Weapons", "Sword"),
    ("WHSHAir", "Whooshes", "Air"),
    ("WHSHFast", "Whooshes", "Fast"),
    ("WHSHFire", "Whooshes", "Fire"),
    ("WHSHMisc", "Whooshes", "Misc"),
    ("WHSHSlow", "Whooshes", "Slow"),
    ("WHSHSwsh", "Whooshes", "Swoosh"),
    ("WINDGust", "Wind", "Gust"),
    ("WINDHwl", "Wind", "Howl"),
    ("WINDInt", "Wind", "Interior"),
    ("WINDLt", "Wind", "Light"),
    ("WINDMisc", "Wind", "Misc"),
    ("WINDStg", "Wind", "Strong"),
    ("WINDVege", "Wind", "Vegetation"),
    ("WOODBrk", "Wood", "Break"),
    ("WOODCrk", "Wood", "Creak"),
    ("WOODCrsh", "Wood", "Crash"),
    ("WOODImpt", "Wood", "Impact"),
    ("WOODMisc", "Wood", "Misc"),
];

/// All official UCS v8.2 top-level category prefixes for fallback validation & label resolution.
const UCS_V82_PREFIXES: &[(&str, &str)] = &[
    ("AIR", "Air"),
    ("ALRM", "Alarms"),
    ("AMBI", "Ambience"),
    ("AMPH", "Amphibians"),
    ("ANIM", "Animals"),
    ("ARCH", "Archival"),
    ("BELL", "Bells"),
    ("BIRD", "Birds"),
    ("BOAT", "Boats"),
    ("BULK", "Bullets"),
    ("CERM", "Ceramics"),
    ("CHEM", "Chemicals"),
    ("CLCK", "Clocks"),
    ("CLTH", "Cloth"),
    ("CMPT", "Computers"),
    ("COMM", "Communications"),
    ("CRTN", "Cartoon"),
    ("CRWD", "Crowds"),
    ("DEST", "Destruction"),
    ("DIRT", "Dirt & Sand"),
    ("DOOR", "Doors"),
    ("DRAW", "Drawers"),
    ("DSGN", "Designed"),
    ("ELEC", "Electricity"),
    ("EQUP", "Equipment"),
    ("EXPL", "Explosions"),
    ("FART", "Farts"),
    ("FEET", "Footsteps"),
    ("FIRE", "Fire"),
    ("FOLY", "Foley"),
    ("FOOD", "Food & Drink"),
    ("FUTR", "Futuristic"),
    ("GAME", "Games"),
    ("GEOM", "Geometric"),
    ("GLAS", "Glass"),
    ("GORE", "Gore"),
    ("GUN", "Guns"),
    ("HORN", "Horns"),
    ("HUMN", "Human"),
    ("ICE", "Ice"),
    ("LASR", "Lasers"),
    ("LEAT", "Leather"),
    ("LIQD", "Liquid & Mud"),
    ("MACH", "Machines"),
    ("MAGC", "Magic"),
    ("MECH", "Mechanical"),
    ("METL", "Metal"),
    ("MOTR", "Motors"),
    ("MOVE", "Movement"),
    ("MUSC", "Musical"),
    ("NATR", "Natural Disaster"),
    ("OBJ", "Objects"),
    ("PAPR", "Paper"),
    ("PLAS", "Plastic"),
    ("RAIN", "Rain"),
    ("ROBT", "Robots"),
    ("ROCK", "Rocks"),
    ("ROPE", "Rope"),
    ("RUBR", "Rubber"),
    ("SCIF", "Sci-Fi"),
    ("SNOW", "Snow"),
    ("SPOR", "Sports"),
    ("SWSH", "Swooshes"),
    ("THUN", "Thunder"),
    ("TOOL", "Tools"),
    ("TOYS", "Toys"),
    ("TRN", "Trains"),
    ("USER", "User Interface"),
    ("VEGE", "Vegetation"),
    ("VEH", "Vehicles"),
    ("VOIC", "Voices"),
    ("WATR", "Water"),
    ("WEAP", "Weapons"),
    ("WEAT", "Weather"),
    ("WHSH", "Whooshes"),
    ("WIND", "Wind"),
    ("WING", "Wings"),
    ("WOOD", "Wood"),
    ("WORK", "Work"),
];

/// Resolve a candidate UCS v8.2 CatID token into `(canonical_cat_id, category, subcategory)`.
pub fn lookup_ucs_v82_cat_id(raw: &str) -> Option<(String, &'static str, &'static str)> {
    let tok = raw.trim().trim_matches(|c: char| !c.is_ascii_alphanumeric());
    if tok.len() < 4 || tok.len() > 16 || !tok.is_ascii() {
        return None;
    }
    if !tok.bytes().all(|b| b.is_ascii_alphanumeric()) {
        return None;
    }
    // 1. Exact CatID match (case-insensitive)
    for &(cid, cat, sub) in UCS_V82_CATIDS {
        if cid.eq_ignore_ascii_case(tok) {
            return Some((cid.to_string(), cat, sub));
        }
    }
    // 2. Prefix match (prefer 4-letter over 3-letter); require uppercase prefix in original token
    //    so ordinary words like "airplanes" or "fireside" are not falsely treated as UCS CatIDs.
    let bytes = tok.as_bytes();
    for &plen in &[4usize, 3usize] {
        if tok.len() <= plen {
            continue;
        }
        let pref = &tok[..plen];
        let rest = &tok[plen..];
        if !pref.bytes().all(|b| b.is_ascii_uppercase()) {
            continue;
        }
        // Remainder must start with uppercase letter (CamelCase `EXPLCustom` or `EXPLBOOM`)
        if !bytes[plen].is_ascii_uppercase() || rest.len() > 12 {
            continue;
        }
        for &(p, cat) in UCS_V82_PREFIXES {
            if p == pref {
                return Some((tok.to_string(), cat, "Custom"));
            }
        }
    }
    None
}

/// Resolve human-readable UCS v8.2 category label for a stored `audio_ucs_cat` (used by DSL `ucs:`).
pub fn ucs_v82_category_label(cat_id: &str) -> Option<&'static str> {
    let tok = cat_id.trim();
    if tok.is_empty() {
        return None;
    }
    for &(cid, cat, _sub) in UCS_V82_CATIDS {
        if cid.eq_ignore_ascii_case(tok) {
            return Some(cat);
        }
    }
    let upper = tok.to_ascii_uppercase();
    for &plen in &[4usize, 3usize] {
        if upper.len() >= plen && upper.as_bytes()[..plen].is_ascii() {
            let pref = &upper[..plen];
            for &(p, cat) in UCS_V82_PREFIXES {
                if p == pref {
                    return Some(cat);
                }
            }
        }
    }
    None
}

/// Parse UCS v8.2 CatID from a standard filename `<CatID>[-UserCat]_<Vendor>_<FXName>.<ext>`.
pub fn parse_ucs_from_filename(file_name: &str) -> Option<(String, &'static str, &'static str)> {
    let base = file_name
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(file_name);
    let stem = base.rsplit_once('.').map(|(s, _)| s).unwrap_or(base);
    let first = stem.split('_').next()?;
    let cat_part = first.split('-').next().unwrap_or(first);
    lookup_ucs_v82_cat_id(cat_part)
}

/// Scan free-form metadata text (BWF description / comments / tags) for a UCS v8.2 CatID token.
pub(crate) fn extract_ucs_from_text(text: &str) -> Option<(String, &'static str, &'static str)> {
    for part in text.split(|c: char| {
        c.is_whitespace() || matches!(c, '_' | '-' | ',' | ';' | ':' | '/' | '|' | '[' | ']' | '(' | ')')
    }) {
        if let Some(hit) = lookup_ucs_v82_cat_id(part) {
            return Some(hit);
        }
    }
    None
}

fn parse_bpm_value(raw: &str) -> Option<f64> {
    let cleaned = raw
        .trim()
        .trim_matches('\0')
        .trim_end_matches(|c: char| c.is_ascii_alphabetic() || c.is_whitespace());
    let v = cleaned.parse::<f64>().ok()?;
    if v.is_finite() && (20.0..=300.0).contains(&v) {
        Some((v * 100.0).round() / 100.0)
    } else {
        None
    }
}

fn parse_lufs_value(raw: &str) -> Option<f64> {
    let lower = raw.trim().trim_matches('\0').to_ascii_lowercase();
    let token = lower
        .split_whitespace()
        .next()?
        .trim_end_matches("lufs")
        .trim_end_matches("lkfs")
        .trim_end_matches("db");
    let v = token.parse::<f64>().ok()?;
    if v.is_finite() && (-70.0..=0.0).contains(&v) {
        Some((v * 10.0).round() / 10.0)
    } else {
        None
    }
}

/// Unified key-value metadata tag applier across WAV LIST INFO, BWF, iXML, FLAC/OGG VorbisComment,
/// MP3 ID3v2 TXXX, CAF `info`, and M4A `ilst ----`.
pub(crate) fn apply_audio_kv_tag(
    key: &str,
    val: &str,
    bpm: &mut Option<f64>,
    musical_key: &mut Option<String>,
    lufs: &mut Option<f64>,
    ucs_cat_id: &mut Option<String>,
    description: &mut Option<String>,
) {
    let k = key.trim().to_ascii_lowercase();
    let v = val.trim().trim_matches('\0').trim();
    if v.is_empty() {
        return;
    }
    match k.as_str() {
        "bpm" | "tbpm" | "tempo" | "f_bpm" | "fbpm" | "itunes:bpm" | "beats_per_minute" => {
            if bpm.is_none() {
                *bpm = parse_bpm_value(v);
            }
        }
        "key" | "tkey" | "initialkey" | "initial_key" | "initial key" | "musicalkey"
        | "musical_key" | "key signature" | "key_signature" | "key_start" | "camelot"
        | "ikey" => {
            if musical_key.is_none() {
                if let Some(cam) = normalize_key_to_camelot(v) {
                    *musical_key = Some(cam.to_string());
                }
            }
        }
        "lufs" | "loudness" | "loudness_value" | "integrated_loudness" | "ebur128_loudness"
        | "itu_loudness" => {
            if lufs.is_none() {
                *lufs = parse_lufs_value(v);
            }
        }
        "replaygain_track_gain" | "r128_track_gain" => {
            if lufs.is_none() {
                let tok = v
                    .split_whitespace()
                    .next()
                    .unwrap_or(v)
                    .trim_end_matches("dB")
                    .trim_end_matches("db");
                if let Ok(rg) = tok.parse::<f64>() {
                    // ReplayGain reference level is -18 LUFS
                    let est = (-18.0 - rg).clamp(-70.0, 0.0);
                    *lufs = Some((est * 10.0).round() / 10.0);
                }
            }
        }
        "catid" | "cat_id" | "ucs" | "ucs_catid" | "ucscatid" | "category_id" => {
            if let Some((cid, _, _)) = lookup_ucs_v82_cat_id(v) {
                *ucs_cat_id = Some(cid);
            }
        }
        "category" | "subcategory" | "genre" | "ignr" | "isbj" => {
            if ucs_cat_id.is_none() {
                if let Some((cid, _, _)) = extract_ucs_from_text(v) {
                    *ucs_cat_id = Some(cid);
                }
            }
        }
        "description" | "comment" | "comments" | "icmt" | "inam" | "fxname" | "note" => {
            if description.is_none() {
                *description = Some(truncate_utf8_prefix(v, 512));
            }
            if ucs_cat_id.is_none() {
                if let Some((cid, _, _)) = extract_ucs_from_text(v) {
                    *ucs_cat_id = Some(cid);
                }
            }
        }
        _ => {}
    }
}

/// Full-file 144 equal-spaced window seek sampler for uncompressed PCM / IEEE float audio.
/// Fixes the 512 KiB prefix truncation defect on long WAV/AIFF/CAF files while keeping I/O bounded.
/// Returns `(waveform_peaks_144, estimated_rms_lufs)`.
fn sample_pcm_144_windows<R: Read + Seek>(
    r: &mut R,
    data_offset: u64,
    data_len: u64,
    channels: u16,
    bits_per_sample: u16,
    is_float: bool,
    big_endian: bool,
    unsigned_8bit: bool,
) -> (Vec<u8>, Option<f64>) {
    const BARS: usize = 144;
    const MAX_FULL_WINDOW_BYTES: u64 = 4096;
    const SUB_WINDOW_PROBES: usize = 4;
    const SUB_WINDOW_BYTES: usize = 1024;

    let bytes_per_sample: usize = match bits_per_sample {
        8 if !is_float => 1,
        16 if !is_float => 2,
        24 if !is_float => 3,
        32 => 4,
        _ => return (Vec::new(), None),
    };
    let ch = (channels.max(1) as usize).min(32);
    let frame_bytes = bytes_per_sample * ch;
    if frame_bytes == 0 || data_len < frame_bytes as u64 {
        return (Vec::new(), None);
    }
    let total_frames = data_len / frame_bytes as u64;
    if total_frames == 0 {
        return (Vec::new(), None);
    }

    let mut peaks = Vec::with_capacity(BARS);
    let mut scratch = vec![0u8; MAX_FULL_WINDOW_BYTES as usize];
    let mut sum_sq: f64 = 0.0;
    let mut sample_count: u64 = 0;

    let decode_buf = |buf: &[u8], peak: &mut f64, sum_sq: &mut f64, cnt: &mut u64| {
        let mut i = 0usize;
        while i + bytes_per_sample <= buf.len() {
            let amp = match (bytes_per_sample, is_float, big_endian) {
                (1, false, _) => {
                    if unsigned_8bit {
                        ((buf[i] as f64) - 128.0).abs() / 128.0
                    } else {
                        ((buf[i] as i8) as f64).abs() / 128.0
                    }
                }
                (2, false, false) => {
                    let s = i16::from_le_bytes([buf[i], buf[i + 1]]) as f64;
                    s.abs() / 32768.0
                }
                (2, false, true) => {
                    let s = i16::from_be_bytes([buf[i], buf[i + 1]]) as f64;
                    s.abs() / 32768.0
                }
                (3, false, false) => {
                    let raw = (buf[i] as i32) | ((buf[i + 1] as i32) << 8) | ((buf[i + 2] as i32) << 16);
                    let signed = (raw << 8) >> 8;
                    (signed as f64).abs() / 8_388_608.0
                }
                (3, false, true) => {
                    let raw = ((buf[i] as i32) << 16) | ((buf[i + 1] as i32) << 8) | (buf[i + 2] as i32);
                    let signed = (raw << 8) >> 8;
                    (signed as f64).abs() / 8_388_608.0
                }
                (4, true, false) => {
                    let f = f32::from_le_bytes([buf[i], buf[i + 1], buf[i + 2], buf[i + 3]]);
                    if f.is_finite() { (f.abs() as f64).min(1.0) } else { 0.0 }
                }
                (4, true, true) => {
                    let f = f32::from_be_bytes([buf[i], buf[i + 1], buf[i + 2], buf[i + 3]]);
                    if f.is_finite() { (f.abs() as f64).min(1.0) } else { 0.0 }
                }
                (4, false, false) => {
                    let s = i32::from_le_bytes([buf[i], buf[i + 1], buf[i + 2], buf[i + 3]]) as f64;
                    s.abs() / 2_147_483_648.0
                }
                (4, false, true) => {
                    let s = i32::from_be_bytes([buf[i], buf[i + 1], buf[i + 2], buf[i + 3]]) as f64;
                    s.abs() / 2_147_483_648.0
                }
                _ => 0.0,
            };
            if amp > *peak {
                *peak = amp;
            }
            *sum_sq += amp * amp;
            *cnt += 1;
            i += bytes_per_sample;
        }
    };

    for b in 0..BARS {
        let f0 = ((b as u64) * total_frames) / (BARS as u64);
        let f1 = ((((b + 1) as u64) * total_frames) / (BARS as u64))
            .max(f0.saturating_add(1))
            .min(total_frames);
        let win_frames = f1.saturating_sub(f0).max(1);
        let win_bytes = win_frames.saturating_mul(frame_bytes as u64);
        let mut peak = 0.0f64;

        if win_bytes <= MAX_FULL_WINDOW_BYTES {
            let want = (win_bytes as usize).min(scratch.len());
            let off = data_offset.saturating_add(f0.saturating_mul(frame_bytes as u64));
            if r.seek(SeekFrom::Start(off)).is_ok() {
                let mut got = 0usize;
                while got < want {
                    match r.read(&mut scratch[got..want]) {
                        Ok(0) | Err(_) => break,
                        Ok(k) => got += k,
                    }
                }
                let aligned = (got / frame_bytes) * frame_bytes;
                decode_buf(&scratch[..aligned], &mut peak, &mut sum_sq, &mut sample_count);
            }
        } else {
            let chunk_bytes = ((SUB_WINDOW_BYTES / frame_bytes).max(1) * frame_bytes).min(scratch.len());
            let chunk_frames = (chunk_bytes / frame_bytes) as u64;
            let max_rel = win_frames.saturating_sub(chunk_frames);
            for p in 0..SUB_WINDOW_PROBES {
                let rel_f = if SUB_WINDOW_PROBES <= 1 {
                    0
                } else {
                    (max_rel * (p as u64)) / ((SUB_WINDOW_PROBES - 1) as u64)
                };
                let off = data_offset.saturating_add(f0.saturating_add(rel_f).saturating_mul(frame_bytes as u64));
                if r.seek(SeekFrom::Start(off)).is_ok() {
                    let mut got = 0usize;
                    while got < chunk_bytes {
                        match r.read(&mut scratch[got..chunk_bytes]) {
                            Ok(0) | Err(_) => break,
                            Ok(k) => got += k,
                        }
                    }
                    let aligned = (got / frame_bytes) * frame_bytes;
                    decode_buf(&scratch[..aligned], &mut peak, &mut sum_sq, &mut sample_count);
                }
            }
        }
        peaks.push((peak * 255.0).round().clamp(0.0, 255.0) as u8);
    }

    let est_lufs = if sample_count > 0 {
        let rms = (sum_sq / (sample_count as f64)).sqrt();
        if rms > 1e-6 {
            let v = (20.0 * rms.log10() - 0.691).clamp(-70.0, 0.0);
            Some((v * 10.0).round() / 10.0)
        } else {
            Some(-70.0)
        }
    } else {
        None
    };

    (peaks, est_lufs)
}

/// Extract text inside `<TAG>...</TAG>` case-insensitively from bounded iXML bytes.
fn extract_xml_tag_value(xml: &str, tag: &str) -> Option<String> {
    let lower = xml.to_ascii_lowercase();
    let open = format!("<{}", tag.to_ascii_lowercase());
    let close = format!("</{}>", tag.to_ascii_lowercase());
    let mut search = 0usize;
    while let Some(rel) = lower[search..].find(&open) {
        let start = search + rel;
        let after = start + open.len();
        let next_ch = lower.as_bytes().get(after).copied();
        if !matches!(next_ch, Some(b'>' | b' ' | b'\t' | b'\r' | b'\n')) {
            search = after;
            continue;
        }
        let gt_rel = lower[after..].find('>')?;
        let body_start = after + gt_rel + 1;
        let close_rel = lower[body_start..].find(&close)?;
        let raw = xml[body_start..body_start + close_rel].trim();
        if !raw.is_empty() {
            return Some(raw.to_string());
        }
        search = body_start + close_rel + close.len();
    }
    None
}

fn parse_ixml_metadata(
    bytes: &[u8],
    bpm: &mut Option<f64>,
    musical_key: &mut Option<String>,
    lufs: &mut Option<f64>,
    ucs_cat_id: &mut Option<String>,
    description: &mut Option<String>,
) {
    let xml = String::from_utf8_lossy(bytes);
    if let Some(v) = extract_xml_tag_value(&xml, "CATID") {
        apply_audio_kv_tag("catid", &v, bpm, musical_key, lufs, ucs_cat_id, description);
    }
    if ucs_cat_id.is_none() {
        for tag in ["CATEGORY", "SUBCATEGORY", "UCS"] {
            if let Some(v) = extract_xml_tag_value(&xml, tag) {
                apply_audio_kv_tag("category", &v, bpm, musical_key, lufs, ucs_cat_id, description);
            }
        }
    }
    for tag in ["BPM", "TEMPO"] {
        if let Some(v) = extract_xml_tag_value(&xml, tag) {
            apply_audio_kv_tag("bpm", &v, bpm, musical_key, lufs, ucs_cat_id, description);
        }
    }
    for tag in ["KEY", "MUSICAL_KEY", "INITIALKEY"] {
        if let Some(v) = extract_xml_tag_value(&xml, tag) {
            apply_audio_kv_tag("key", &v, bpm, musical_key, lufs, ucs_cat_id, description);
        }
    }
    for tag in ["LOUDNESS_VALUE", "LOUDNESS", "LUFS", "INTEGRATED_LOUDNESS"] {
        if let Some(v) = extract_xml_tag_value(&xml, tag) {
            apply_audio_kv_tag("lufs", &v, bpm, musical_key, lufs, ucs_cat_id, description);
        }
    }
    for tag in ["DESCRIPTION", "FXNAME", "NOTE", "USER"] {
        if let Some(v) = extract_xml_tag_value(&xml, tag) {
            apply_audio_kv_tag("description", &v, bpm, musical_key, lufs, ucs_cat_id, description);
        }
    }
}

fn parse_bext_chunk(
    payload: &[u8],
    bpm: &mut Option<f64>,
    musical_key: &mut Option<String>,
    lufs: &mut Option<f64>,
    ucs_cat_id: &mut Option<String>,
    description: &mut Option<String>,
) {
    if payload.is_empty() {
        return;
    }
    // Description: bytes 0..256 (null-terminated)
    let desc_end = payload.len().min(256);
    let desc_raw = &payload[..desc_end];
    let desc_z = desc_raw.iter().position(|&b| b == 0).unwrap_or(desc_raw.len());
    let desc = String::from_utf8_lossy(&desc_raw[..desc_z]).trim().to_string();
    if !desc.is_empty() {
        if description.is_none() {
            *description = Some(truncate_utf8_prefix(&desc, 512));
        }
        if ucs_cat_id.is_none() {
            if let Some((cid, _, _)) = extract_ucs_from_text(&desc) {
                *ucs_cat_id = Some(cid);
            }
        }
        // Soundminer / BWF key=val pairs inside Description (e.g. "BPM=128", "KEY=Am", "CATID=EXPLBoom")
        for seg in desc.split(|c: char| matches!(c, '\r' | '\n' | ';' | '|')) {
            if let Some((k, v)) = seg.split_once('=').or_else(|| seg.split_once(':')) {
                let kk = k.trim();
                if matches!(
                    kk.to_ascii_lowercase().as_str(),
                    "bpm" | "tempo" | "key" | "lufs" | "loudness" | "catid" | "ucs"
                ) {
                    apply_audio_kv_tag(kk, v, bpm, musical_key, lufs, ucs_cat_id, description);
                }
            }
        }
    }
    // BWF v2 LoudnessValue at offset 412..414 (i16 LE, units = 0.01 LUFS; 0x7FFF = undefined)
    if payload.len() >= 414 {
        let ver = u16::from_le_bytes([payload[346], payload[347]]);
        if ver >= 2 {
            let lv = i16::from_le_bytes([payload[412], payload[413]]);
            if lv != i16::MAX && (-7000..=0).contains(&lv) {
                *lufs = Some(((lv as f64) / 100.0 * 10.0).round() / 10.0);
            }
        }
    }
    // CodingHistory (offset 602..)
    if payload.len() > 602 && ucs_cat_id.is_none() {
        let ch = String::from_utf8_lossy(&payload[602..payload.len().min(4096)]);
        if let Some((cid, _, _)) = extract_ucs_from_text(&ch) {
            *ucs_cat_id = Some(cid);
        }
    }
}

fn decode_id3_text_bytes(enc: u8, raw: &[u8]) -> String {
    match enc {
        0 => raw
            .iter()
            .take_while(|&&b| b != 0)
            .map(|&b| b as char)
            .collect(),
        1 => {
            // UTF-16 with BOM
            if raw.len() < 2 {
                return String::new();
            }
            let (be, body) = if raw[0] == 0xFE && raw[1] == 0xFF {
                (true, &raw[2..])
            } else if raw[0] == 0xFF && raw[1] == 0xFE {
                (false, &raw[2..])
            } else {
                (false, raw)
            };
            let mut units = Vec::with_capacity(body.len() / 2);
            for ch in body.chunks_exact(2) {
                let u = if be {
                    u16::from_be_bytes([ch[0], ch[1]])
                } else {
                    u16::from_le_bytes([ch[0], ch[1]])
                };
                if u == 0 {
                    break;
                }
                units.push(u);
            }
            String::from_utf16_lossy(&units)
        }
        2 => {
            let mut units = Vec::with_capacity(raw.len() / 2);
            for ch in raw.chunks_exact(2) {
                let u = u16::from_be_bytes([ch[0], ch[1]]);
                if u == 0 {
                    break;
                }
                units.push(u);
            }
            String::from_utf16_lossy(&units)
        }
        _ => {
            let z = raw.iter().position(|&b| b == 0).unwrap_or(raw.len());
            String::from_utf8_lossy(&raw[..z]).into_owned()
        }
    }
}

fn split_id3_encoded_pair(enc: u8, raw: &[u8]) -> (String, String) {
    if enc == 1 || enc == 2 {
        // UTF-16 double-zero terminator on 2-byte boundary
        let mut i = 0usize;
        while i + 1 < raw.len() {
            if raw[i] == 0 && raw[i + 1] == 0 {
                let left = decode_id3_text_bytes(enc, &raw[..i]);
                let right = decode_id3_text_bytes(enc, &raw[i + 2..]);
                return (left, right);
            }
            i += 2;
        }
        (decode_id3_text_bytes(enc, raw), String::new())
    } else if let Some(z) = raw.iter().position(|&b| b == 0) {
        (
            decode_id3_text_bytes(enc, &raw[..z]),
            decode_id3_text_bytes(enc, &raw[z + 1..]),
        )
    } else {
        (decode_id3_text_bytes(enc, raw), String::new())
    }
}

/// Parse ID3v2.3 / ID3v2.4 frames (`TBPM`, `TKEY`, `TXXX`, `COMM`, `TCON`, `TIT2`) from an ID3 block.
/// Returns the total byte length of the ID3v2 tag (including 10-byte header).
fn parse_id3v2_metadata(
    data: &[u8],
    bpm: &mut Option<f64>,
    musical_key: &mut Option<String>,
    lufs: &mut Option<f64>,
    ucs_cat_id: &mut Option<String>,
    description: &mut Option<String>,
) -> usize {
    if data.len() < 10 || &data[0..3] != b"ID3" {
        return 0;
    }
    let ver_major = data[3];
    let flags = data[5];
    let tag_sz = (((data[6] & 0x7F) as usize) << 21)
        | (((data[7] & 0x7F) as usize) << 14)
        | (((data[8] & 0x7F) as usize) << 7)
        | ((data[9] & 0x7F) as usize);
    let total_tag = 10usize.saturating_add(tag_sz);
    let end = total_tag.min(data.len());
    if ver_major != 3 && ver_major != 4 {
        return total_tag;
    }
    let mut pos = 10usize;
    if (flags & 0x40) != 0 && pos + 4 <= end {
        let ext_sz = if ver_major == 4 {
            (((data[pos] & 0x7F) as usize) << 21)
                | (((data[pos + 1] & 0x7F) as usize) << 14)
                | (((data[pos + 2] & 0x7F) as usize) << 7)
                | ((data[pos + 3] & 0x7F) as usize)
        } else {
            4 + u32::from_be_bytes([data[pos], data[pos + 1], data[pos + 2], data[pos + 3]]) as usize
        };
        pos = pos.saturating_add(ext_sz);
    }

    let mut frames_seen = 0usize;
    while pos + 10 <= end && frames_seen < 512 {
        let fid = &data[pos..pos + 4];
        if fid == [0, 0, 0, 0] || !fid.iter().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit()) {
            break;
        }
        frames_seen += 1;
        let fsz = if ver_major == 4 {
            (((data[pos + 4] & 0x7F) as usize) << 21)
                | (((data[pos + 5] & 0x7F) as usize) << 14)
                | (((data[pos + 6] & 0x7F) as usize) << 7)
                | ((data[pos + 7] & 0x7F) as usize)
        } else {
            u32::from_be_bytes([data[pos + 4], data[pos + 5], data[pos + 6], data[pos + 7]]) as usize
        };
        let fbody = pos + 10;
        let fnext = fbody.saturating_add(fsz);
        if fsz == 0 || fnext > end {
            break;
        }
        let body = &data[fbody..fnext];
        if !body.is_empty() {
            let enc = body[0];
            let payload = &body[1..];
            match fid {
                b"TBPM" => {
                    let s = decode_id3_text_bytes(enc, payload);
                    apply_audio_kv_tag("bpm", &s, bpm, musical_key, lufs, ucs_cat_id, description);
                }
                b"TKEY" => {
                    let s = decode_id3_text_bytes(enc, payload);
                    apply_audio_kv_tag("key", &s, bpm, musical_key, lufs, ucs_cat_id, description);
                }
                b"TXXX" => {
                    let (desc_k, val_s) = split_id3_encoded_pair(enc, payload);
                    apply_audio_kv_tag(&desc_k, &val_s, bpm, musical_key, lufs, ucs_cat_id, description);
                }
                b"COMM" if payload.len() >= 4 => {
                    let (_short_desc, txt) = split_id3_encoded_pair(enc, &payload[3..]);
                    apply_audio_kv_tag("comment", &txt, bpm, musical_key, lufs, ucs_cat_id, description);
                }
                b"TCON" | b"TIT2" | b"TIT3" => {
                    let s = decode_id3_text_bytes(enc, payload);
                    if ucs_cat_id.is_none() {
                        if let Some((cid, _, _)) = extract_ucs_from_text(&s) {
                            *ucs_cat_id = Some(cid);
                        }
                    }
                }
                _ => {}
            }
        }
        pos = fnext;
    }
    total_tag
}

/// Parse a VorbisComment block (used by FLAC metadata block 4 and OGG Vorbis / OpusTags).
fn parse_vorbis_comment_block(
    block: &[u8],
    bpm: &mut Option<f64>,
    musical_key: &mut Option<String>,
    lufs: &mut Option<f64>,
    ucs_cat_id: &mut Option<String>,
    description: &mut Option<String>,
) {
    if block.len() < 8 {
        return;
    }
    let vlen = u32::from_le_bytes([block[0], block[1], block[2], block[3]]) as usize;
    let Some(mut pos) = 4usize.checked_add(vlen) else {
        return;
    };
    if pos + 4 > block.len() {
        return;
    }
    let count = u32::from_le_bytes([block[pos], block[pos + 1], block[pos + 2], block[pos + 3]]) as usize;
    pos += 4;
    for _ in 0..count.min(512) {
        if pos + 4 > block.len() {
            break;
        }
        let clen = u32::from_le_bytes([block[pos], block[pos + 1], block[pos + 2], block[pos + 3]]) as usize;
        pos += 4;
        if pos + clen > block.len() {
            break;
        }
        let s = String::from_utf8_lossy(&block[pos..pos + clen]);
        if let Some((k, v)) = s.split_once('=') {
            apply_audio_kv_tag(k, v, bpm, musical_key, lufs, ucs_cat_id, description);
        }
        pos += clen;
    }
}

pub(crate) fn probe_wav_reader<R: Read + Seek>(r: &mut R, total_len: u64) -> MediaMetaProbe {
    let mut out = MediaMetaProbe::default();
    if total_len < 12 || r.seek(SeekFrom::Start(0)).is_err() {
        return out;
    }
    let mut head = [0u8; 12];
    if r.read_exact(&mut head).is_err() {
        return out;
    }
    let is_rf64 = &head[0..4] == b"RF64" || &head[0..4] == b"BW64";
    if (&head[0..4] != b"RIFF" && !is_rf64) || &head[8..12] != b"WAVE" {
        return out;
    }

    let mut pos = 12u64;
    let mut audio_format = 1u16;
    let mut channels = 0u16;
    let mut sample_rate = 0u32;
    let mut byte_rate = 0u32;
    let mut bits_per_sample = 16u16;
    let mut rf64_data_len = 0u64;
    let mut data_offset = 0u64;
    let mut declared_data_len = 0u64;
    let mut data_len = 0u64;
    let mut bpm: Option<f64> = None;
    let mut key: Option<String> = None;
    let mut lufs: Option<f64> = None;
    let mut ucs_cat_id: Option<String> = None;
    let mut description: Option<String> = None;
    let mut is_loop = false;

    let mut chdr = [0u8; 8];
    for _ in 0..2048 {
        if pos + 8 > total_len {
            break;
        }
        if r.seek(SeekFrom::Start(pos)).is_err() || r.read_exact(&mut chdr).is_err() {
            break;
        }
        let fcc = [chdr[0], chdr[1], chdr[2], chdr[3]];
        let sz32 = u32::from_le_bytes([chdr[4], chdr[5], chdr[6], chdr[7]]);
        let body = pos + 8;
        let chunk_len: u64 = if &fcc == b"data" && sz32 == u32::MAX && rf64_data_len > 0 {
            rf64_data_len
        } else {
            sz32 as u64
        };
        let avail = total_len.saturating_sub(body);
        let clamped_len = chunk_len.min(avail);

        match &fcc {
            b"ds64" if clamped_len >= 16 => {
                let mut b = [0u8; 28];
                let want = (clamped_len as usize).min(28);
                if r.read_exact(&mut b[..want]).is_ok() && want >= 16 {
                    rf64_data_len = u64::from_le_bytes([
                        b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15],
                    ]);
                }
            }
            b"fmt " if clamped_len >= 16 => {
                let want = (clamped_len as usize).min(64);
                let mut b = vec![0u8; want];
                if r.read_exact(&mut b).is_ok() {
                    audio_format = u16::from_le_bytes([b[0], b[1]]);
                    channels = u16::from_le_bytes([b[2], b[3]]);
                    sample_rate = u32::from_le_bytes([b[4], b[5], b[6], b[7]]);
                    byte_rate = u32::from_le_bytes([b[8], b[9], b[10], b[11]]);
                    bits_per_sample = u16::from_le_bytes([b[14], b[15]]);
                    if audio_format == 0xFFFE && b.len() >= 40 {
                        // WAVE_FORMAT_EXTENSIBLE: SubFormat GUID first 2 bytes (1=PCM, 3=IEEE float)
                        audio_format = u16::from_le_bytes([b[24], b[25]]);
                    }
                }
            }
            b"data" => {
                if declared_data_len == 0 {
                    data_offset = body;
                    declared_data_len = chunk_len;
                    data_len = clamped_len;
                }
            }
            b"bext" if clamped_len > 0 && clamped_len <= 262_144 => {
                let mut b = vec![0u8; clamped_len as usize];
                if r.read_exact(&mut b).is_ok() {
                    parse_bext_chunk(&b, &mut bpm, &mut key, &mut lufs, &mut ucs_cat_id, &mut description);
                }
            }
            b"iXML" | b"ixml" if clamped_len > 0 && clamped_len <= 524_288 => {
                let mut b = vec![0u8; clamped_len as usize];
                if r.read_exact(&mut b).is_ok() {
                    parse_ixml_metadata(&b, &mut bpm, &mut key, &mut lufs, &mut ucs_cat_id, &mut description);
                }
            }
            b"acid" | b"ACID" if clamped_len >= 24 => {
                let mut b = [0u8; 24];
                if r.read_exact(&mut b).is_ok() {
                    let flags = u32::from_le_bytes([b[0], b[1], b[2], b[3]]);
                    if (flags & 0x01) == 0 {
                        is_loop = true;
                    }
                    let tempo = f32::from_le_bytes([b[20], b[21], b[22], b[23]]) as f64;
                    if bpm.is_none() && tempo.is_finite() && (20.0..=300.0).contains(&tempo) {
                        bpm = Some((tempo * 100.0).round() / 100.0);
                    }
                }
            }
            b"smpl" if clamped_len >= 36 => {
                let mut b = [0u8; 36];
                if r.read_exact(&mut b).is_ok() {
                    let num_loops = u32::from_le_bytes([b[28], b[29], b[30], b[31]]);
                    if num_loops > 0 {
                        is_loop = true;
                    }
                }
            }
            b"LIST" if clamped_len >= 4 && clamped_len <= 262_144 => {
                let mut b = vec![0u8; clamped_len as usize];
                if r.read_exact(&mut b).is_ok() && &b[0..4] == b"INFO" {
                    let mut p = 4usize;
                    while p + 8 <= b.len() {
                        let sfcc = &b[p..p + 4];
                        let ssz = u32::from_le_bytes([b[p + 4], b[p + 5], b[p + 6], b[p + 7]]) as usize;
                        let sb = p + 8;
                        let se = sb.saturating_add(ssz).min(b.len());
                        if se > sb {
                            let sk = String::from_utf8_lossy(sfcc);
                            let sv = String::from_utf8_lossy(&b[sb..se]);
                            apply_audio_kv_tag(
                                &sk,
                                &sv,
                                &mut bpm,
                                &mut key,
                                &mut lufs,
                                &mut ucs_cat_id,
                                &mut description,
                            );
                        }
                        let step = 8usize.saturating_add(ssz).saturating_add(ssz & 1);
                        if step < 8 {
                            break;
                        }
                        p = p.saturating_add(step);
                    }
                }
            }
            b"id3 " | b"ID3 " if clamped_len >= 10 && clamped_len <= 262_144 => {
                let mut b = vec![0u8; clamped_len as usize];
                if r.read_exact(&mut b).is_ok() {
                    parse_id3v2_metadata(&b, &mut bpm, &mut key, &mut lufs, &mut ucs_cat_id, &mut description);
                }
            }
            _ => {}
        }

        let step = 8u64.saturating_add(chunk_len).saturating_add(chunk_len & 1);
        if step < 8 {
            break;
        }
        let Some(next) = pos.checked_add(step) else {
            break;
        };
        if next <= pos {
            break;
        }
        pos = next;
    }

    let computed_byte_rate = if byte_rate > 0 {
        byte_rate as u64
    } else if sample_rate > 0 && channels > 0 && bits_per_sample > 0 {
        (sample_rate as u64) * (channels as u64) * ((bits_per_sample as u64) / 8)
    } else {
        0
    };
    let duration_sec = if computed_byte_rate > 0 && declared_data_len > 0 {
        Some(declared_data_len as f64 / computed_byte_rate as f64)
    } else {
        None
    };

    let (waveform_peaks, est_lufs) = if data_offset > 0
        && data_len > 0
        && (audio_format == 1 || audio_format == 3)
        && channels > 0
    {
        sample_pcm_144_windows(
            r,
            data_offset,
            data_len,
            channels,
            bits_per_sample,
            audio_format == 3,
            false,
            bits_per_sample == 8,
        )
    } else {
        (Vec::new(), None)
    };
    if lufs.is_none() {
        lufs = est_lufs;
    }

    out.audio = Some(AudioProbeMeta {
        codec: "wav".to_string(),
        duration_sec,
        sample_rate: if sample_rate > 0 { Some(sample_rate) } else { None },
        channels: if channels > 0 { Some(channels) } else { None },
        bitrate_kbps: if computed_byte_rate > 0 {
            Some(((computed_byte_rate * 8) / 1000).min(u32::MAX as u64) as u32)
        } else {
            None
        },
        bpm,
        waveform_peaks,
        key,
        lufs,
        ucs_cat_id,
        bits_per_sample: if bits_per_sample > 0 { Some(bits_per_sample) } else { None },
        is_loop,
        description,
    });
    out
}


/// Decode an IEEE-754 80-bit big-endian extended float (used by AIFF `COMM` sampleRate).
fn parse_ieee_extended_80(b: &[u8; 10]) -> f64 {
    let sign = if (b[0] & 0x80) != 0 { -1.0 } else { 1.0 };
    let exp = (((b[0] & 0x7F) as i32) << 8) | (b[1] as i32);
    let mant = u64::from_be_bytes([b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9]]);
    if exp == 0 && mant == 0 {
        return 0.0;
    }
    if exp == 0x7FFF {
        return 0.0;
    }
    let f = (mant as f64) * 2.0f64.powi(exp - 16383 - 63);
    sign * f
}

pub(crate) fn probe_aiff_reader<R: Read + Seek>(r: &mut R, total_len: u64) -> MediaMetaProbe {
    let mut out = MediaMetaProbe::default();
    if total_len < 12 || r.seek(SeekFrom::Start(0)).is_err() {
        return out;
    }
    let mut head = [0u8; 12];
    if r.read_exact(&mut head).is_err() {
        return out;
    }
    if &head[0..4] != b"FORM" || (&head[8..12] != b"AIFF" && &head[8..12] != b"AIFC") {
        return out;
    }
    let is_aifc = &head[8..12] == b"AIFC";
    let mut pos = 12u64;
    let mut channels = 0u16;
    let mut num_frames = 0u32;
    let mut bits_per_sample = 16u16;
    let mut sample_rate = 0u32;
    let mut is_float = false;
    let mut big_endian = true;
    let mut can_sample_pcm = true;
    let mut ssnd_offset = 0u64;
    let mut ssnd_len = 0u64;
    let mut bpm: Option<f64> = None;
    let mut key: Option<String> = None;
    let mut lufs: Option<f64> = None;
    let mut ucs_cat_id: Option<String> = None;
    let mut description: Option<String> = None;
    let mut is_loop = false;

    let mut chdr = [0u8; 8];
    for _ in 0..1024 {
        if pos + 8 > total_len {
            break;
        }
        if r.seek(SeekFrom::Start(pos)).is_err() || r.read_exact(&mut chdr).is_err() {
            break;
        }
        let fcc = [chdr[0], chdr[1], chdr[2], chdr[3]];
        let sz = u32::from_be_bytes([chdr[4], chdr[5], chdr[6], chdr[7]]) as u64;
        let body = pos + 8;
        let clamped = sz.min(total_len.saturating_sub(body));

        match &fcc {
            b"COMM" if clamped >= 18 => {
                let want = (clamped as usize).min(32);
                let mut b = vec![0u8; want];
                if r.read_exact(&mut b).is_ok() {
                    channels = u16::from_be_bytes([b[0], b[1]]);
                    num_frames = u32::from_be_bytes([b[2], b[3], b[4], b[5]]);
                    bits_per_sample = u16::from_be_bytes([b[6], b[7]]);
                    let sr_f = parse_ieee_extended_80(&[
                        b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15], b[16], b[17],
                    ]);
                    if sr_f.is_finite() && sr_f >= 8000.0 && sr_f <= 768_000.0 {
                        sample_rate = sr_f.round() as u32;
                    }
                    if is_aifc && b.len() >= 22 {
                        match &b[18..22] {
                            b"NONE" | b"twos" => {
                                big_endian = true;
                                is_float = false;
                            }
                            b"sowt" => {
                                big_endian = false;
                                is_float = false;
                            }
                            b"fl32" | b"FL32" => {
                                big_endian = true;
                                is_float = true;
                                bits_per_sample = 32;
                            }
                            _ => {
                                can_sample_pcm = false;
                            }
                        }
                    }
                }
            }
            b"SSND" if clamped >= 8 => {
                let mut sb = [0u8; 8];
                if r.read_exact(&mut sb).is_ok() {
                    let data_off = u32::from_be_bytes([sb[0], sb[1], sb[2], sb[3]]) as u64;
                    let start = body.saturating_add(8).saturating_add(data_off);
                    let end = body.saturating_add(clamped);
                    if end > start {
                        ssnd_offset = start;
                        ssnd_len = end - start;
                    }
                }
            }
            b"INST" if clamped >= 20 => {
                let mut b = [0u8; 20];
                if r.read_exact(&mut b).is_ok() {
                    let sustain_mode = u16::from_be_bytes([b[8], b[9]]);
                    let release_mode = u16::from_be_bytes([b[14], b[15]]);
                    if sustain_mode > 0 || release_mode > 0 {
                        is_loop = true;
                    }
                }
            }
            b"ID3 " | b"id3 " if clamped >= 10 && clamped <= 262_144 => {
                let mut b = vec![0u8; clamped as usize];
                if r.read_exact(&mut b).is_ok() {
                    parse_id3v2_metadata(&b, &mut bpm, &mut key, &mut lufs, &mut ucs_cat_id, &mut description);
                }
            }
            b"iXML" | b"ixml" if clamped > 0 && clamped <= 524_288 => {
                let mut b = vec![0u8; clamped as usize];
                if r.read_exact(&mut b).is_ok() {
                    parse_ixml_metadata(&b, &mut bpm, &mut key, &mut lufs, &mut ucs_cat_id, &mut description);
                }
            }
            b"bext" if clamped > 0 && clamped <= 262_144 => {
                let mut b = vec![0u8; clamped as usize];
                if r.read_exact(&mut b).is_ok() {
                    parse_bext_chunk(&b, &mut bpm, &mut key, &mut lufs, &mut ucs_cat_id, &mut description);
                }
            }
            b"NAME" | b"ANNO" | b"AUTH" if clamped > 0 && clamped <= 65_536 => {
                let mut b = vec![0u8; clamped as usize];
                if r.read_exact(&mut b).is_ok() {
                    let s = String::from_utf8_lossy(&b);
                    apply_audio_kv_tag("comment", &s, &mut bpm, &mut key, &mut lufs, &mut ucs_cat_id, &mut description);
                }
            }
            _ => {}
        }

        let step = 8u64.saturating_add(sz).saturating_add(sz & 1);
        if step < 8 {
            break;
        }
        let Some(next) = pos.checked_add(step) else {
            break;
        };
        if next <= pos {
            break;
        }
        pos = next;
    }

    let duration_sec = if sample_rate > 0 && num_frames > 0 {
        Some(num_frames as f64 / sample_rate as f64)
    } else {
        None
    };
    let bitrate_kbps = if sample_rate > 0 && channels > 0 && bits_per_sample > 0 {
        Some(((sample_rate as u64 * channels as u64 * bits_per_sample as u64) / 1000).min(u32::MAX as u64) as u32)
    } else {
        None
    };

    let (waveform_peaks, est_lufs) = if can_sample_pcm && ssnd_offset > 0 && ssnd_len > 0 && channels > 0 {
        sample_pcm_144_windows(
            r,
            ssnd_offset,
            ssnd_len,
            channels,
            bits_per_sample,
            is_float,
            big_endian,
            false,
        )
    } else {
        (Vec::new(), None)
    };
    if lufs.is_none() {
        lufs = est_lufs;
    }

    out.audio = Some(AudioProbeMeta {
        codec: if is_aifc { "aifc" } else { "aiff" }.to_string(),
        duration_sec,
        sample_rate: if sample_rate > 0 { Some(sample_rate) } else { None },
        channels: if channels > 0 { Some(channels) } else { None },
        bitrate_kbps,
        bpm,
        waveform_peaks,
        key,
        lufs,
        ucs_cat_id,
        bits_per_sample: if bits_per_sample > 0 { Some(bits_per_sample) } else { None },
        is_loop,
        description,
    });
    out
}


pub(crate) fn probe_caf_reader<R: Read + Seek>(r: &mut R, total_len: u64) -> MediaMetaProbe {
    let mut out = MediaMetaProbe::default();
    if total_len < 20 || r.seek(SeekFrom::Start(0)).is_err() {
        return out;
    }
    let mut head = [0u8; 8];
    if r.read_exact(&mut head).is_err() || &head[0..4] != b"caff" {
        return out;
    }

    let mut pos = 8u64;
    let mut sample_rate = 0u32;
    let mut format_id = [0u8; 4];
    let mut format_flags = 0u32;
    let mut bytes_per_packet = 0u32;
    let mut frames_per_packet = 0u32;
    let mut channels = 0u16;
    let mut bits_per_channel = 0u16;
    let mut pakt_valid_frames: Option<u64> = None;
    let mut data_offset = 0u64;
    let mut data_len = 0u64;
    let mut bpm: Option<f64> = None;
    let mut key: Option<String> = None;
    let mut lufs: Option<f64> = None;
    let mut ucs_cat_id: Option<String> = None;
    let mut description: Option<String> = None;

    let mut chdr = [0u8; 12];
    for _ in 0..512 {
        if pos + 12 > total_len {
            break;
        }
        if r.seek(SeekFrom::Start(pos)).is_err() || r.read_exact(&mut chdr).is_err() {
            break;
        }
        let fcc = [chdr[0], chdr[1], chdr[2], chdr[3]];
        let raw_sz = i64::from_be_bytes([
            chdr[4], chdr[5], chdr[6], chdr[7], chdr[8], chdr[9], chdr[10], chdr[11],
        ]);
        let body = pos + 12;
        let chunk_len = if raw_sz < 0 {
            total_len.saturating_sub(body)
        } else {
            (raw_sz as u64).min(total_len.saturating_sub(body))
        };

        match &fcc {
            b"desc" if chunk_len >= 32 => {
                let mut b = [0u8; 32];
                if r.read_exact(&mut b).is_ok() {
                    let sr = f64::from_be_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]]);
                    if sr.is_finite() && sr >= 8000.0 && sr <= 768_000.0 {
                        sample_rate = sr.round() as u32;
                    }
                    format_id = [b[8], b[9], b[10], b[11]];
                    format_flags = u32::from_be_bytes([b[12], b[13], b[14], b[15]]);
                    bytes_per_packet = u32::from_be_bytes([b[16], b[17], b[18], b[19]]);
                    frames_per_packet = u32::from_be_bytes([b[20], b[21], b[22], b[23]]);
                    channels = u32::from_be_bytes([b[24], b[25], b[26], b[27]]).min(u16::MAX as u32) as u16;
                    bits_per_channel =
                        u32::from_be_bytes([b[28], b[29], b[30], b[31]]).min(u16::MAX as u32) as u16;
                }
            }
            b"pakt" if chunk_len >= 24 => {
                let mut b = [0u8; 24];
                if r.read_exact(&mut b).is_ok() {
                    let vf = i64::from_be_bytes([b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]]);
                    if vf > 0 {
                        pakt_valid_frames = Some(vf as u64);
                    }
                }
            }
            b"info" if chunk_len >= 4 && chunk_len <= 262_144 => {
                let mut b = vec![0u8; chunk_len as usize];
                if r.read_exact(&mut b).is_ok() {
                    let count = u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as usize;
                    let mut p = 4usize;
                    for _ in 0..count.min(256) {
                        let Some(z1) = b[p..].iter().position(|&x| x == 0) else {
                            break;
                        };
                        let k = String::from_utf8_lossy(&b[p..p + z1]).into_owned();
                        p += z1 + 1;
                        if p >= b.len() {
                            break;
                        }
                        let Some(z2) = b[p..].iter().position(|&x| x == 0) else {
                            break;
                        };
                        let v = String::from_utf8_lossy(&b[p..p + z2]).into_owned();
                        p += z2 + 1;
                        apply_audio_kv_tag(&k, &v, &mut bpm, &mut key, &mut lufs, &mut ucs_cat_id, &mut description);
                    }
                }
            }
            b"iXML" | b"ixml" if chunk_len > 0 && chunk_len <= 524_288 => {
                let mut b = vec![0u8; chunk_len as usize];
                if r.read_exact(&mut b).is_ok() {
                    parse_ixml_metadata(&b, &mut bpm, &mut key, &mut lufs, &mut ucs_cat_id, &mut description);
                }
            }
            b"data" if chunk_len > 4 => {
                // First 4 bytes of CAF `data` chunk are `editCount`
                data_offset = body + 4;
                data_len = chunk_len - 4;
            }
            _ => {}
        }

        if raw_sz < 0 {
            break;
        }
        let Some(next) = body.checked_add(chunk_len) else {
            break;
        };
        if next <= pos {
            break;
        }
        pos = next;
    }

    let duration_sec = if sample_rate > 0 {
        if let Some(vf) = pakt_valid_frames {
            Some(vf as f64 / sample_rate as f64)
        } else if bytes_per_packet > 0 && frames_per_packet > 0 && data_len > 0 {
            let packets = data_len as f64 / bytes_per_packet as f64;
            Some((packets * frames_per_packet as f64) / sample_rate as f64)
        } else {
            None
        }
    } else {
        None
    };

    let codec = match &format_id {
        b"lpcm" => "caf_pcm",
        b"aac " => "aac",
        b"alac" => "alac",
        b"opus" => "opus",
        b"flac" => "flac",
        b".mp3" => "mp3",
        _ => "caf",
    }
    .to_string();

    let (waveform_peaks, est_lufs) = if &format_id == b"lpcm"
        && data_offset > 0
        && data_len > 0
        && channels > 0
        && bits_per_channel > 0
    {
        let is_float = (format_flags & 1) != 0;
        let is_le = (format_flags & 2) != 0;
        sample_pcm_144_windows(
            r,
            data_offset,
            data_len,
            channels,
            bits_per_channel,
            is_float,
            !is_le,
            false,
        )
    } else {
        (Vec::new(), None)
    };
    if lufs.is_none() {
        lufs = est_lufs;
    }

    let bitrate_kbps = duration_sec
        .filter(|&d| d > 0.0)
        .map(|d| (((data_len as f64) * 8.0) / (d * 1000.0)).round().clamp(1.0, 100_000.0) as u32);

    out.audio = Some(AudioProbeMeta {
        codec,
        duration_sec,
        sample_rate: if sample_rate > 0 { Some(sample_rate) } else { None },
        channels: if channels > 0 { Some(channels) } else { None },
        bitrate_kbps,
        bpm,
        waveform_peaks,
        key,
        lufs,
        ucs_cat_id,
        bits_per_sample: if bits_per_channel > 0 { Some(bits_per_channel) } else { None },
        is_loop: false,
        description,
    });
    out
}


pub(crate) fn probe_flac_reader<R: Read + Seek>(r: &mut R, total_len: u64) -> MediaMetaProbe {
    let mut out = MediaMetaProbe::default();
    if total_len < 42 || r.seek(SeekFrom::Start(0)).is_err() {
        return out;
    }
    let mut sig = [0u8; 4];
    if r.read_exact(&mut sig).is_err() || &sig != b"fLaC" {
        return out;
    }

    let mut pos = 4u64;
    let mut sr: Option<u32> = None;
    let mut ch: Option<u16> = None;
    let mut bps: Option<u16> = None;
    let mut duration_sec: Option<f64> = None;
    let mut bpm: Option<f64> = None;
    let mut key: Option<String> = None;
    let mut lufs: Option<f64> = None;
    let mut ucs_cat_id: Option<String> = None;
    let mut description: Option<String> = None;

    let mut hdr = [0u8; 4];
    for _ in 0..128 {
        if pos + 4 > total_len {
            break;
        }
        if r.seek(SeekFrom::Start(pos)).is_err() || r.read_exact(&mut hdr).is_err() {
            break;
        }
        let is_last = (hdr[0] & 0x80) != 0;
        let btype = hdr[0] & 0x7F;
        let blen = (((hdr[1] as usize) << 16) | ((hdr[2] as usize) << 8) | (hdr[3] as usize)) as u64;
        let body = pos + 4;
        let next = body.saturating_add(blen);
        if next > total_len {
            break;
        }

        if btype == 0 && blen >= 34 {
            let mut si = [0u8; 34];
            if r.read_exact(&mut si).is_ok() {
                let sample_rate =
                    ((si[10] as u32) << 12) | ((si[11] as u32) << 4) | ((si[12] as u32) >> 4);
                let channels = (((si[12] >> 1) & 0x07) as u16) + 1;
                let bits = ((((si[12] & 0x01) as u16) << 4) | ((si[13] >> 4) as u16)) + 1;
                let total_samples: u64 = (((si[13] & 0x0F) as u64) << 32)
                    | ((si[14] as u64) << 24)
                    | ((si[15] as u64) << 16)
                    | ((si[16] as u64) << 8)
                    | (si[17] as u64);
                if sample_rate > 0 {
                    sr = Some(sample_rate);
                    if total_samples > 0 {
                        duration_sec = Some(total_samples as f64 / sample_rate as f64);
                    }
                }
                ch = Some(channels);
                bps = Some(bits);
            }
        } else if btype == 4 && blen >= 8 && blen <= 262_144 {
            // VORBIS_COMMENT
            let mut vc = vec![0u8; blen as usize];
            if r.read_exact(&mut vc).is_ok() {
                parse_vorbis_comment_block(
                    &vc,
                    &mut bpm,
                    &mut key,
                    &mut lufs,
                    &mut ucs_cat_id,
                    &mut description,
                );
            }
        }

        pos = next;
        if is_last {
            break;
        }
    }

    let bitrate_kbps = duration_sec
        .filter(|&d| d > 0.0)
        .map(|d| (((total_len as f64) * 8.0) / (d * 1000.0)).round().clamp(1.0, 100_000.0) as u32);

    if sr.is_some() || ch.is_some() {
        out.audio = Some(AudioProbeMeta {
            codec: "flac".to_string(),
            duration_sec,
            sample_rate: sr,
            channels: ch,
            bitrate_kbps,
            bpm,
            waveform_peaks: Vec::new(),
            key,
            lufs,
            ucs_cat_id,
            bits_per_sample: bps,
            is_loop: false,
            description,
        });
    }
    out
}


pub(crate) fn probe_ogg_reader<R: Read + Seek>(f: &mut R, total: u64) -> MediaMetaProbe {
    let mut out = MediaMetaProbe::default();
    if f.seek(SeekFrom::Start(0)).is_err() {
        return out;
    }
    let mut head = vec![0u8; total.min(65_536) as usize];
    if f.read_exact(&mut head).is_err() {
        return out;
    }
    let mut codec = "ogg".to_string();
    let mut sr: Option<u32> = None;
    let mut ch: Option<u16> = None;
    let mut bpm: Option<f64> = None;
    let mut key: Option<String> = None;
    let mut lufs: Option<f64> = None;
    let mut ucs_cat_id: Option<String> = None;
    let mut description: Option<String> = None;

    if let Some(p) = head.windows(7).position(|w| w == b"\x01vorbis") {
        codec = "vorbis".to_string();
        if p + 16 <= head.len() {
            ch = Some(head[p + 11] as u16);
            sr = Some(u32::from_le_bytes([head[p + 12], head[p + 13], head[p + 14], head[p + 15]]));
        }
        if let Some(cp) = head.windows(7).position(|w| w == b"\x03vorbis") {
            if cp + 7 < head.len() {
                parse_vorbis_comment_block(
                    &head[cp + 7..],
                    &mut bpm,
                    &mut key,
                    &mut lufs,
                    &mut ucs_cat_id,
                    &mut description,
                );
            }
        }
    } else if let Some(p) = head.windows(8).position(|w| w == b"OpusHead") {
        codec = "opus".to_string();
        if p + 16 <= head.len() {
            ch = Some(head[p + 9] as u16);
            sr = Some(48_000); // Opus granule positions are always 48kHz
        }
        if let Some(cp) = head.windows(8).position(|w| w == b"OpusTags") {
            if cp + 8 < head.len() {
                parse_vorbis_comment_block(
                    &head[cp + 8..],
                    &mut bpm,
                    &mut key,
                    &mut lufs,
                    &mut ucs_cat_id,
                    &mut description,
                );
            }
        }
    }
    let mut dur = None;
    if let Some(rate) = sr.filter(|&r| r > 0) {
        let tail_start = total.saturating_sub(65_536);
        if f.seek(SeekFrom::Start(tail_start)).is_ok() {
            let mut tail = vec![0u8; (total - tail_start) as usize];
            if f.read_exact(&mut tail).is_ok() {
                if let Some(p) = tail.windows(4).rposition(|w| w == b"OggS") {
                    if p + 14 <= tail.len() {
                        let granule = u64::from_le_bytes([
                            tail[p + 6], tail[p + 7], tail[p + 8], tail[p + 9],
                            tail[p + 10], tail[p + 11], tail[p + 12], tail[p + 13],
                        ]);
                        if granule > 0 && granule != u64::MAX {
                            dur = Some(granule as f64 / rate as f64);
                        }
                    }
                }
            }
        }
    }
    out.audio = Some(AudioProbeMeta {
        codec,
        duration_sec: dur,
        sample_rate: sr,
        channels: ch,
        bitrate_kbps: None,
        bpm,
        waveform_peaks: Vec::new(),
        key,
        lufs,
        ucs_cat_id,
        bits_per_sample: None,
        is_loop: false,
        description,
    });
    out
}

pub(crate) fn probe_mp3_reader<R: Read + Seek>(r: &mut R, total: u64) -> MediaMetaProbe {
    let mut out = MediaMetaProbe::default();
    if total < 4 || r.seek(SeekFrom::Start(0)).is_err() {
        return out;
    }
    let head_len = total.min(262_144) as usize;
    let mut buf = vec![0u8; head_len];
    if r.read_exact(&mut buf).is_err() {
        return out;
    }
    let mut bpm: Option<f64> = None;
    let mut key: Option<String> = None;
    let mut lufs: Option<f64> = None;
    let mut ucs_cat_id: Option<String> = None;
    let mut description: Option<String> = None;

    let off = if buf.len() >= 10 && &buf[0..3] == b"ID3" {
        parse_id3v2_metadata(&buf, &mut bpm, &mut key, &mut lufs, &mut ucs_cat_id, &mut description)
    } else {
        0usize
    };

    let audio_bytes = total.saturating_sub(off as u64);
    let scan_buf: Vec<u8> = if off < buf.len() {
        buf[off..buf.len().min(off + 8192)].to_vec()
    } else if r.seek(SeekFrom::Start(off as u64)).is_ok() {
        let mut b2 = vec![0u8; (total.saturating_sub(off as u64)).min(8192) as usize];
        if r.read_exact(&mut b2).is_ok() { b2 } else { Vec::new() }
    } else {
        Vec::new()
    };

    let mut sr = None;
    let mut br = None;
    let mut ch = None;
    const MPEG1_L3_BR: [u32; 16] = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0];
    const MPEG2_L3_BR: [u32; 16] = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0];
    const MPEG1_SR: [u32; 4] = [44100, 48000, 32000, 0];
    const MPEG2_SR: [u32; 4] = [22050, 24000, 16000, 0];

    for i in 0..scan_buf.len().saturating_sub(4) {
        if scan_buf[i] == 0xFF && (scan_buf[i + 1] & 0xE0) == 0xE0 {
            let ver_bits = (scan_buf[i + 1] >> 3) & 0x03;
            let layer_bits = (scan_buf[i + 1] >> 1) & 0x03;
            let br_idx = ((scan_buf[i + 2] >> 4) & 0x0F) as usize;
            let sr_idx = ((scan_buf[i + 2] >> 2) & 0x03) as usize;
            let mode = (scan_buf[i + 3] >> 6) & 0x03;
            if layer_bits == 1 && br_idx > 0 && br_idx < 15 && sr_idx < 3 {
                if ver_bits == 3 {
                    br = Some(MPEG1_L3_BR[br_idx]);
                    sr = Some(MPEG1_SR[sr_idx]);
                    ch = Some(if mode == 3 { 1 } else { 2 });
                    break;
                } else if ver_bits == 2 {
                    br = Some(MPEG2_L3_BR[br_idx]);
                    sr = Some(MPEG2_SR[sr_idx]);
                    ch = Some(if mode == 3 { 1 } else { 2 });
                    break;
                }
            }
        }
    }
    let duration_sec = br
        .filter(|&b| b > 0)
        .map(|kbps| (audio_bytes as f64 * 8.0) / (kbps as f64 * 1000.0));
    out.audio = Some(AudioProbeMeta {
        codec: "mp3".to_string(),
        duration_sec,
        sample_rate: sr,
        channels: ch,
        bitrate_kbps: br,
        bpm,
        waveform_peaks: Vec::new(),
        key,
        lufs,
        ucs_cat_id,
        bits_per_sample: None,
        is_loop: false,
        description,
    });
    out
}


